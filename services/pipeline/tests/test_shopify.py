import itertools
import json
from pathlib import Path

import httpx
import pytest

from tag_pipeline import shopify, store_client
from tag_pipeline.catalog import FeedImage
from tag_pipeline.shopify import Throttle, TooManyPagesError

FIXTURE = json.loads((Path(__file__).parent / "fixtures" / "shopify_products.json").read_text())


class FakeClock:
    def __init__(self) -> None:
        self.now = 100.0
        self.slept: list[float] = []

    def __call__(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.slept.append(seconds)
        self.now += seconds


def no_wait() -> Throttle:
    return Throttle(0, sleep=lambda _: None)


@pytest.mark.parametrize(
    ("price", "cents"),
    [("128.00", 12800), ("128.5", 12850), ("0.995", 100), (" 12 ", 1200), (None, None), ("free", None), ("-1", None)],
)
def test_price_cents(price: str | None, cents: int | None) -> None:
    assert shopify.price_cents(price) == cents


@pytest.mark.parametrize(
    ("tags", "departments"),
    [
        (["Men"], ["men"]),
        (["womens", "Summer"], ["women"]),
        (["gender:Women", "gender:men"], ["men", "women"]),
        (["allbirds::gender => mens"], ["men"]),
        (["Unisex"], ["unisex"]),
        (["menswear-collab", "YGroup_mens-runner", "women-owned brand"], []),
        ([], []),
    ],
)
def test_departments_come_only_from_whole_gender_tags(tags: list[str], departments: list[str]) -> None:
    assert shopify.departments(tags) == departments


def test_normalizes_a_product() -> None:
    product = shopify.normalize(FIXTURE["products"][0], "shop.example.com", "USD")

    assert product is not None
    assert product.external_id == "1001"
    assert product.url == "https://shop.example.com/products/wool-overshirt"
    assert product.brand == "Example Goods"
    assert product.price_cents == 12850
    assert product.currency == "USD"
    assert product.department == ["men"]
    assert product.product_type == "Shirts"
    assert product.tags == ["gender:Men", "outerwear", "FW26"]
    assert product.available
    assert product.images == [
        FeedImage(url="https://cdn.shopify.com/s/files/overshirt-front.jpg?v=1", width=1600, height=2000),
        FeedImage(url="https://cdn.shopify.com/s/files/overshirt-back.jpg?v=1", width=1600, height=2000),
    ]


def test_normalizes_comma_separated_tags_and_sold_out_products() -> None:
    product = shopify.normalize(FIXTURE["products"][1], "shop.example.com", "USD")

    assert product is not None
    assert product.department == ["women"]
    assert product.tags == ["Womens", "summer"]
    assert not product.available


def colored(
    option_values: list[str], *, linked: int | None = None, in_stock: list[str] | None = None, title: str = "Tee"
) -> dict[str, object]:
    return {
        "id": 1,
        "title": title,
        "handle": "tee",
        "options": [
            {"name": "Size", "position": 1, "values": ["S"]},
            {"name": "Color", "position": 2, "values": ["Black", "Red", "Green"]},
        ],
        "variants": [
            {
                "id": number,
                "price": "20.00",
                "option1": "S",
                "option2": value,
                "available": in_stock is None or value in in_stock,
            }
            for number, value in enumerate(option_values)
        ],
        "images": [
            {"id": 9, "position": 2, "src": "https://cdn.shopify.com/back.jpg", "variant_ids": []},
            {
                "id": 8,
                "position": 1,
                "src": "https://cdn.shopify.com/front.jpg",
                "variant_ids": [] if linked is None else [linked],
            },
        ],
    }


@pytest.mark.parametrize(
    ("raw", "colors"),
    [
        (colored(["Washed Black", "Washed Black"]), ["black"]),
        (colored(["Black", "Red"], linked=1), ["red"]),
        (colored(["Black", "Red"], linked=1, in_stock=["Black"]), ["red"]),
        (colored(["Black", "Red"], title="Tee - Red"), ["red"]),
        (colored(["Black", "Red", "Green"], in_stock=["Black", "Green"]), ["black", "green"]),
        (colored(["Black", "Aurora"], linked=1), []),
        (colored([]), []),
    ],
)
def test_a_product_has_the_color_its_main_photo_shows(raw: dict[str, object], colors: list[str]) -> None:
    product = shopify.normalize(raw, "shop.example.com", "USD")

    assert product is not None
    assert product.colors == colors


def test_the_color_option_wins_over_another_color_option() -> None:
    raw = colored(["Slate"]) | {"options": [{"name": "Parent Color"}, {"name": "Colour"}]}
    raw["variants"] = [{"id": 1, "price": "20.00", "option1": "Washed Black", "option2": "Slate", "available": True}]

    product = shopify.normalize(raw, "shop.example.com", "USD")

    assert product is not None
    assert product.colors == ["gray"]


@pytest.mark.parametrize("options", [None, "Color", [None], [{"name": 7}], [{"name": "Color"}] * 5])
def test_odd_color_fields_never_make_a_product_invalid(options: object) -> None:
    raw = colored(["Red"]) | {"options": options}
    raw["variants"] = [{"id": "x", "price": "20.00", "option1": 5, "option2": ["Red"], "available": True}]
    raw["images"] = [{"src": "https://cdn.shopify.com/front.jpg", "variant_ids": "all"}]

    product = shopify.normalize(raw, "shop.example.com", "USD")

    assert product is not None
    assert product.problems("Example Goods") == []
    assert product.colors == []


def test_colors_leave_the_content_hash_and_stored_photos_alone() -> None:
    raw = colored(["Black", "Red"], linked=1)
    plain = raw | {"options": None, "images": [{"position": 1, "src": "https://cdn.shopify.com/front.jpg"}]}
    linked = raw | {"images": [{"position": 1, "src": "https://cdn.shopify.com/front.jpg", "variant_ids": [1]}]}

    before = shopify.normalize(plain, "shop.example.com", "USD")
    after = shopify.normalize(linked, "shop.example.com", "USD")

    assert before is not None and after is not None
    assert (before.colors, after.colors) == ([], ["red"])
    assert after.content_hash() == before.content_hash()
    assert [image.model_dump() for image in after.images] == [
        {"url": "https://cdn.shopify.com/front.jpg", "width": None, "height": None}
    ]


def test_the_content_hash_is_the_one_stored_before_colors() -> None:
    product = shopify.normalize(FIXTURE["products"][0], "shop.example.com", "USD")

    assert product is not None
    assert product.content_hash() == "b9851e487af5e3b66a7128a3bc1b93c83e1729a1b814f0e2840fdee0aeb6815f"


def test_a_product_without_an_id_is_dropped() -> None:
    assert shopify.normalize(FIXTURE["products"][3], "shop.example.com", "USD") is None


def test_throttle_spaces_calls() -> None:
    clock = FakeClock()
    throttle = Throttle(0.5, clock=clock, sleep=clock.sleep)

    throttle.wait()
    clock.now += 0.2
    throttle.wait()
    clock.now += 1
    throttle.wait()

    assert clock.slept == [pytest.approx(0.3)]


def test_fetch_pages_pages_until_a_short_page(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(shopify, "PAGE_SIZE", 2)
    pages = {1: [{"id": 1}, {"id": 2}], 2: [{"id": 3}, {"id": 4}], 3: [{"id": 5}]}
    requests: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        requests.append(request)
        return httpx.Response(200, json={"products": pages[int(request.url.params["page"])]})

    with shopify.client(httpx.MockTransport(handler)) as http:
        products = [p for page in shopify.fetch_pages(http, "shop.example.com", no_wait()) for p in page]

    assert [p["id"] for p in products] == [1, 2, 3, 4, 5]
    assert [str(r.url) for r in requests] == [
        f"https://shop.example.com/products.json?limit=2&page={n}" for n in (1, 2, 3)
    ]
    assert requests[0].headers["User-Agent"] == store_client.USER_AGENT
    assert "Tag" in store_client.USER_AGENT
    assert "@" not in store_client.USER_AGENT


def test_fetch_pages_waits_for_the_throttle_before_every_request(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(shopify, "PAGE_SIZE", 1)
    clock = FakeClock()
    throttle = Throttle(shopify.MIN_REQUEST_INTERVAL, clock=clock, sleep=clock.sleep)
    times: list[float] = []

    def handler(request: httpx.Request) -> httpx.Response:
        times.append(clock.now)
        page = int(request.url.params["page"])
        return httpx.Response(200, json={"products": [{"id": page}] if page < 4 else []})

    with shopify.client(httpx.MockTransport(handler)) as http:
        list(shopify.fetch_pages(http, "shop.example.com", throttle))

    gaps = [later - earlier for earlier, later in itertools.pairwise(times)]
    assert gaps == [pytest.approx(0.5)] * 3


def test_fetch_pages_stops_at_the_page_cap(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(shopify, "PAGE_SIZE", 1)
    monkeypatch.setattr(shopify, "MAX_PAGES", 3)
    transport = httpx.MockTransport(lambda request: httpx.Response(200, json={"products": [{"id": 1}]}))

    with shopify.client(transport) as http, pytest.raises(TooManyPagesError):
        list(shopify.fetch_pages(http, "shop.example.com", no_wait()))


def test_fetch_pages_raises_on_an_error_status() -> None:
    transport = httpx.MockTransport(lambda request: httpx.Response(429))

    with shopify.client(transport) as http, pytest.raises(httpx.HTTPStatusError):
        list(shopify.fetch_pages(http, "shop.example.com", no_wait()))


def meta_answer(body: dict[str, object]) -> httpx.MockTransport:
    return httpx.MockTransport(lambda request: httpx.Response(200, json=body))


def test_fetch_meta() -> None:
    with shopify.client(meta_answer({"id": 2147483999, "currency": "cad", "country": "ca", "name": "Shop"})) as http:
        meta = shopify.fetch_meta(http, "shop.example.com", no_wait())

    assert meta == shopify.StoreMeta(currency="CAD", shop_id="2147483999", country="CA")


@pytest.mark.parametrize(
    "odd", [{}, {"id": None, "country": None}, {"id": True, "country": "Canada"}, {"id": "x", "country": 1}]
)
def test_fetch_meta_leaves_out_a_missing_or_odd_shop_id_and_country(odd: dict[str, object]) -> None:
    with shopify.client(meta_answer({"currency": "USD", **odd})) as http:
        meta = shopify.fetch_meta(http, "shop.example.com", no_wait())

    assert meta == shopify.StoreMeta(currency="USD", shop_id=None, country=None)


def test_fetch_meta_requires_a_currency() -> None:
    with shopify.client(meta_answer({"name": "Shop"})) as http, pytest.raises(ValueError, match="no currency"):
        shopify.fetch_meta(http, "shop.example.com", no_wait())


POLICY = "https://shop.example.com/policies/shipping-policy"


@pytest.mark.parametrize(
    ("answers", "found"),
    [
        ({POLICY: httpx.Response(200, text="<h1>Shipping</h1>")}, True),
        (
            {
                POLICY: httpx.Response(
                    301, headers={"Location": "https://www.example.com/en/policies/shipping-policy"}
                ),
                "https://www.example.com/en/policies/shipping-policy": httpx.Response(200),
            },
            True,
        ),
        ({POLICY: httpx.Response(404)}, False),
        ({POLICY: httpx.Response(403)}, None),
        ({POLICY: httpx.Response(429)}, None),
        ({POLICY: httpx.Response(503)}, None),
        (
            {
                POLICY: httpx.Response(302, headers={"Location": "/password"}),
                "https://shop.example.com/password": httpx.Response(200),
            },
            None,
        ),
        ({POLICY: httpx.Response(302, headers={"Location": "https://10.0.0.5/"})}, None),
        ({}, None),
    ],
    ids=["found", "found on its other domain", "404", "403", "429", "503", "password page", "unsafe redirect", "down"],
)
def test_has_shipping_policy(answers: dict[str, httpx.Response], found: bool | None) -> None:
    def handler(request: httpx.Request) -> httpx.Response:
        if str(request.url) not in answers:
            raise httpx.ConnectError("refused")
        return answers[str(request.url)]

    with shopify.client(httpx.MockTransport(handler)) as http:
        assert shopify.has_shipping_policy(http, "shop.example.com", no_wait()) is found


def test_a_price_beyond_the_integer_column_is_no_price() -> None:
    assert shopify.price_cents("21474836.47") == 2147483647
    assert shopify.price_cents("21474836.48") is None
    assert shopify.price_cents("150000000.00") is None


def test_nested_nulls_and_numeric_prices_are_tolerated() -> None:
    raw = {
        "id": 7,
        "title": "Tote",
        "handle": "tote",
        "tags": None,
        "variants": [{"price": 45, "available": True}, {"price": 39.5, "available": None}],
        "images": None,
    }

    product = shopify.normalize(raw, "shop.example.com", "USD")

    assert product is not None
    assert (product.price_cents, product.department, product.images, product.available) == (3950, [], [], True)
    assert shopify.normalize({**raw, "variants": None}, "shop.example.com", "USD") is not None


def test_a_product_that_does_not_parse_keeps_its_id_and_is_invalid() -> None:
    raw = {"id": "8", "title": "Odd", "handle": "odd", "variants": ["not a variant"], "images": [{"src": 5}]}

    product = shopify.normalize(raw, "shop.example.com", "USD")

    assert product is not None
    assert (product.external_id, product.title, product.url) == ("8", "Odd", "https://shop.example.com/products/odd")
    assert product.problems("Example Goods") == ["image", "price"]


@pytest.mark.parametrize("raw", [{"title": "No id", "variants": "x"}, {"id": None}, {"id": True}, "junk"])
def test_a_product_without_an_id_is_still_dropped(raw: object) -> None:
    assert shopify.normalize(raw, "shop.example.com", "USD") is None


@pytest.mark.parametrize(
    "response",
    [
        httpx.Response(200, text="<html>Password required</html>"),
        httpx.Response(200, json=["not", "an", "object"]),
        httpx.Response(200, json={"products": "nope"}),
    ],
)
def test_fetch_pages_rejects_a_malformed_page(response: httpx.Response) -> None:
    transport = httpx.MockTransport(lambda request: response)

    with shopify.client(transport) as http, pytest.raises(shopify.MalformedResponseError):
        list(shopify.fetch_pages(http, "shop.example.com", no_wait()))
