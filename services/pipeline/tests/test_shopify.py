import itertools
import json
from pathlib import Path

import httpx
import pytest

from tag_pipeline import shopify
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
    assert product.available
    assert product.images == [
        FeedImage(url="https://cdn.shopify.com/s/files/overshirt-front.jpg?v=1", width=1600, height=2000),
        FeedImage(url="https://cdn.shopify.com/s/files/overshirt-back.jpg?v=1", width=1600, height=2000),
    ]


def test_normalizes_comma_separated_tags_and_sold_out_products() -> None:
    product = shopify.normalize(FIXTURE["products"][1], "shop.example.com", "USD")

    assert product is not None
    assert product.department == ["women"]
    assert not product.available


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


def test_fetch_products_pages_until_a_short_page(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(shopify, "PAGE_SIZE", 2)
    pages = {1: [{"id": 1}, {"id": 2}], 2: [{"id": 3}, {"id": 4}], 3: [{"id": 5}]}
    requests: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        requests.append(request)
        return httpx.Response(200, json={"products": pages[int(request.url.params["page"])]})

    with shopify.client(httpx.MockTransport(handler)) as http:
        products = list(shopify.fetch_products(http, "shop.example.com", no_wait()))

    assert [p["id"] for p in products] == [1, 2, 3, 4, 5]
    assert [str(r.url) for r in requests] == [
        f"https://shop.example.com/products.json?limit=2&page={n}" for n in (1, 2, 3)
    ]
    assert requests[0].headers["User-Agent"] == shopify.USER_AGENT
    assert "Tag" in shopify.USER_AGENT
    assert "@" not in shopify.USER_AGENT


def test_fetch_products_waits_for_the_throttle_before_every_request(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(shopify, "PAGE_SIZE", 1)
    clock = FakeClock()
    throttle = Throttle(shopify.MIN_REQUEST_INTERVAL, clock=clock, sleep=clock.sleep)
    times: list[float] = []

    def handler(request: httpx.Request) -> httpx.Response:
        times.append(clock.now)
        page = int(request.url.params["page"])
        return httpx.Response(200, json={"products": [{"id": page}] if page < 4 else []})

    with shopify.client(httpx.MockTransport(handler)) as http:
        list(shopify.fetch_products(http, "shop.example.com", throttle))

    gaps = [later - earlier for earlier, later in itertools.pairwise(times)]
    assert gaps == [pytest.approx(0.5)] * 3


def test_fetch_products_stops_at_the_page_cap(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(shopify, "PAGE_SIZE", 1)
    monkeypatch.setattr(shopify, "MAX_PAGES", 3)
    transport = httpx.MockTransport(lambda request: httpx.Response(200, json={"products": [{"id": 1}]}))

    with shopify.client(transport) as http, pytest.raises(TooManyPagesError):
        list(shopify.fetch_products(http, "shop.example.com", no_wait()))


def test_fetch_products_raises_on_an_error_status() -> None:
    transport = httpx.MockTransport(lambda request: httpx.Response(429))

    with shopify.client(transport) as http, pytest.raises(httpx.HTTPStatusError):
        list(shopify.fetch_products(http, "shop.example.com", no_wait()))


def test_fetch_currency() -> None:
    transport = httpx.MockTransport(lambda request: httpx.Response(200, json={"currency": "cad"}))

    with shopify.client(transport) as http:
        assert shopify.fetch_currency(http, "shop.example.com", no_wait()) == "CAD"


def test_fetch_currency_requires_one() -> None:
    transport = httpx.MockTransport(lambda request: httpx.Response(200, json={"name": "Shop"}))

    with shopify.client(transport) as http, pytest.raises(ValueError, match="no currency"):
        shopify.fetch_currency(http, "shop.example.com", no_wait())
