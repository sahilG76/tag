import copy
import json
import threading
from collections.abc import Iterator
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any
from uuid import UUID

import httpx
import pytest
from psycopg import Connection
from pydantic import JsonValue

from tag_pipeline import refresh, shopify
from tag_pipeline.admin import sources
from tag_pipeline.admin.sources import NewSource
from tag_pipeline.handlers import HANDLERS
from tag_pipeline.jobs import enqueue
from tag_pipeline.refresh import NotRefreshableError, ProductNotFoundError, Refresh, refresh_product
from tag_pipeline.shopify import DomainThrottles
from tag_pipeline.worker import run_once

FIXTURE = json.loads((Path(__file__).parent / "fixtures" / "shopify_products.json").read_text())
MISSING = UUID("01900000-0000-7000-8000-00000000ffff")


class FakeShop:
    def __init__(self) -> None:
        self.product: dict[str, Any] | None = copy.deepcopy(FIXTURE["products"][0])
        self.status = 200
        self.requests: list[httpx.Request] = []

    def __call__(self, request: httpx.Request) -> httpx.Response:
        self.requests.append(request)
        if self.status != 200:
            return httpx.Response(self.status)
        if self.product is None:
            return httpx.Response(404)
        return httpx.Response(200, json={"product": self.product})


class FakeClock:
    def __init__(self) -> None:
        self.now = 100.0
        self.slept: list[float] = []

    def __call__(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.slept.append(seconds)
        self.now += seconds


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    conn.execute("truncate sources cascade")
    yield conn


@pytest.fixture
def shop(monkeypatch: pytest.MonkeyPatch) -> FakeShop:
    fake = FakeShop()
    real_client = shopify.client
    monkeypatch.setattr(shopify, "client", lambda transport=None: real_client(httpx.MockTransport(fake)))
    monkeypatch.setattr(refresh, "THROTTLES", DomainThrottles(0))
    return fake


def add_product(db: Connection, kind: str = "shopify", handle: str | None = "wool-overshirt") -> UUID:
    feed_url = "https://feeds.example.com/x.csv" if kind == "affiliate" else None
    source = sources.add_source(
        db,
        NewSource.model_validate(
            {"kind": kind, "name": "Example Goods", "domain": "shop.example.com", "feed_url": feed_url}
        ),
    )
    row = db.execute(
        """
        insert into products
          (source_id, external_id, handle, title, store_name, url, price_cents, currency, availability)
        values (%s, '1001', %s, 'Wool Overshirt', 'Example Goods', 'https://shop.example.com/products/wool-overshirt',
                9900, 'USD', 'unavailable')
        returning id
        """,
        (source.id, handle),
    ).fetchone()
    assert row is not None
    product_id: UUID = row[0]
    return product_id


def stored(db: Connection, product_id: UUID) -> tuple[int, str, datetime | None]:
    row = db.execute(
        "select price_cents, availability, refreshed_at from products where id = %s", (product_id,)
    ).fetchone()
    assert row is not None
    return row[0], row[1], row[2]


def test_updates_price_and_availability_from_the_product_json(db: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)

    assert refresh_product(db, product_id) == Refresh.UPDATED

    price, availability, refreshed_at = stored(db, product_id)
    assert (price, availability) == (12850, "available")
    assert refreshed_at is not None
    assert [str(request.url) for request in shop.requests] == ["https://shop.example.com/products/wool-overshirt.json"]
    assert shop.requests[0].headers["User-Agent"] == shopify.USER_AGENT


def test_a_price_change_at_the_shop_is_stored(db: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)
    refresh_product(db, product_id)
    assert shop.product is not None
    for variant in shop.product["variants"]:
        variant["price"] = "99.00"
        variant["available"] = False

    refresh_product(db, product_id)

    assert stored(db, product_id)[:2] == (9900, "unavailable")


def test_a_product_gone_from_the_shop_keeps_its_data(db: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)
    shop.product = None

    assert refresh_product(db, product_id) == Refresh.GONE

    price, availability, refreshed_at = stored(db, product_id)
    assert (price, availability) == (9900, "unavailable")
    assert refreshed_at is not None


def test_a_handle_that_now_names_another_product_keeps_the_data(db: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)
    assert shop.product is not None
    shop.product["id"] = 2002

    assert refresh_product(db, product_id) == Refresh.GONE
    assert stored(db, product_id)[:2] == (9900, "unavailable")


def test_a_shop_error_raises_and_changes_nothing(db: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)
    shop.status = 503

    with pytest.raises(httpx.HTTPStatusError):
        refresh_product(db, product_id)

    assert stored(db, product_id) == (9900, "unavailable", None)


def test_skips_the_shop_when_already_refreshed_since(db: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)
    refresh_product(db, product_id)

    result = refresh_product(db, product_id, unless_refreshed_since=datetime.now(UTC) - timedelta(minutes=1))

    assert result == Refresh.SKIPPED
    assert len(shop.requests) == 1


def test_unknown_products_are_not_found(db: Connection, shop: FakeShop) -> None:
    with pytest.raises(ProductNotFoundError):
        refresh_product(db, MISSING)


@pytest.mark.parametrize(("kind", "handle"), [("affiliate", "wool-overshirt"), ("shopify", None)])
def test_only_shopify_products_with_a_handle_are_refreshed(
    db: Connection, shop: FakeShop, kind: str, handle: str | None
) -> None:
    product_id = add_product(db, kind=kind, handle=handle)

    with pytest.raises(NotRefreshableError):
        refresh_product(db, product_id)
    assert shop.requests == []


def test_paused_sources_are_not_refreshed(db: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)
    db.execute("update sources set status = 'paused'")

    with pytest.raises(NotRefreshableError):
        refresh_product(db, product_id)
    assert shop.requests == []


def test_domain_throttles_space_requests_to_one_domain_but_not_across_domains() -> None:
    clock = FakeClock()
    throttles = DomainThrottles(shopify.MIN_REQUEST_INTERVAL, clock=clock, sleep=clock.sleep)

    throttles.wait("shop.example.com")
    throttles.wait("other.example.com")
    throttles.wait("SHOP.example.com")

    assert clock.slept == [pytest.approx(shopify.MIN_REQUEST_INTERVAL)]


def test_domain_throttles_are_shared_between_threads() -> None:
    clock = FakeClock()
    lock = threading.Lock()

    def sleep(seconds: float) -> None:
        with lock:
            clock.sleep(seconds)

    throttles = DomainThrottles(1.0, clock=clock, sleep=sleep)
    threads = [threading.Thread(target=throttles.wait, args=("shop.example.com",)) for _ in range(4)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()

    assert clock.now == pytest.approx(103.0)


def test_the_refresh_job_updates_the_product(db: Connection, lock_conn: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)
    enqueue(db, refresh.JOB_KIND, {"product_id": str(product_id)})

    assert run_once(db, lock_conn, HANDLERS)

    assert stored(db, product_id)[:2] == (12850, "available")
    assert db.execute("select status from jobs").fetchone() == ("done",)


def test_the_refresh_job_skips_products_refreshed_after_it_was_queued(
    db: Connection, lock_conn: Connection, shop: FakeShop
) -> None:
    product_id = add_product(db)
    enqueue(db, refresh.JOB_KIND, {"product_id": str(product_id)})
    db.execute("update jobs set created_at = now() - interval '1 minute'")
    db.execute("update products set refreshed_at = now() where id = %s", (product_id,))

    assert run_once(db, lock_conn, HANDLERS)

    assert shop.requests == []
    assert db.execute("select status from jobs").fetchone() == ("done",)


@pytest.mark.parametrize("payload", [{}, {"product_id": "nope"}, {"product_id": str(MISSING)}])
def test_the_refresh_job_fails_for_good_without_a_refreshable_product(
    db: Connection, lock_conn: Connection, shop: FakeShop, payload: JsonValue
) -> None:
    enqueue(db, refresh.JOB_KIND, payload)

    run_once(db, lock_conn, HANDLERS)

    assert db.execute("select status from jobs").fetchone() == ("failed",)


def test_the_refresh_job_retries_when_the_shop_fails(db: Connection, lock_conn: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)
    shop.status = 503
    enqueue(db, refresh.JOB_KIND, {"product_id": str(product_id)})

    run_once(db, lock_conn, HANDLERS)

    assert db.execute("select status from jobs").fetchone() == ("queued",)
