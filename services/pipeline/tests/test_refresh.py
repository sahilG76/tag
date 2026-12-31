import copy
import json
import threading
from collections.abc import Callable, Iterator
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any
from uuid import UUID

import httpx
import pytest
from psycopg import Connection
from pydantic import JsonValue

from tag_pipeline import importer, refresh, shopify, store_client
from tag_pipeline.admin import sources
from tag_pipeline.admin.sources import NewSource
from tag_pipeline.config import Settings
from tag_pipeline.handlers import HANDLERS
from tag_pipeline.jobs import PermanentJobError, enqueue
from tag_pipeline.refresh import (
    DEFAULT_PAUSE_SECONDS,
    MAX_PAUSE_SECONDS,
    NotRefreshableError,
    ProductNotFoundError,
    Refresh,
    StorePauses,
    refresh_product,
)
from tag_pipeline.shopify import DomainThrottles
from tag_pipeline.worker import refresher, run_once

pytestmark = pytest.mark.usefixtures("in_production")

FIXTURE = json.loads((Path(__file__).parent / "fixtures" / "shopify_product.js.json").read_text())
MISSING = UUID("01900000-0000-7000-8000-00000000ffff")


class FakeShop:
    def __init__(self) -> None:
        self.product: dict[str, Any] | None = copy.deepcopy(FIXTURE)
        self.status = 200
        self.headers: dict[str, str] = {}
        self.requests: list[httpx.Request] = []

    def __call__(self, request: httpx.Request) -> httpx.Response:
        self.requests.append(request)
        if self.status != 200:
            return httpx.Response(self.status, headers=self.headers)
        if self.product is None:
            return httpx.Response(404)
        return httpx.Response(200, json=self.product)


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


WALL_NOW = datetime(2026, 12, 23, 12, 0, tzinfo=UTC)


@pytest.fixture
def pause_clock(monkeypatch: pytest.MonkeyPatch) -> FakeClock:
    clock = FakeClock()
    monkeypatch.setattr(refresh, "PAUSES", StorePauses(clock=clock, now=lambda: WALL_NOW))
    return clock


@pytest.fixture
def shop(monkeypatch: pytest.MonkeyPatch, pause_clock: FakeClock) -> FakeShop:
    fake = FakeShop()
    real_client = shopify.client
    monkeypatch.setattr(shopify, "client", lambda transport=None: real_client(httpx.MockTransport(fake)))
    monkeypatch.setattr(shopify, "THROTTLES", DomainThrottles(0))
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


def test_updates_price_and_availability_from_the_product_js(db: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)

    assert refresh_product(db, product_id) == Refresh.UPDATED

    price, availability, refreshed_at = stored(db, product_id)
    assert (price, availability) == (12850, "available")
    assert refreshed_at is not None
    assert [str(request.url) for request in shop.requests] == ["https://shop.example.com/products/wool-overshirt.js"]
    assert shop.requests[0].headers["User-Agent"] == store_client.USER_AGENT


def test_a_hidden_tagged_product_is_still_refreshed(
    db: Connection, shop: FakeShop, tag_product: Callable[[UUID], None]
) -> None:
    product_id = add_product(db)
    tag_product(product_id)
    db.execute("update products set listed = false")

    assert refresh_product(db, product_id) == Refresh.UPDATED
    assert stored(db, product_id)[:2] == (12850, "available")


def test_a_price_change_at_the_shop_is_stored(db: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)
    refresh_product(db, product_id)
    assert shop.product is not None
    shop.product["price_min"] = 9900
    shop.product["available"] = False

    refresh_product(db, product_id)

    assert stored(db, product_id)[:2] == (9900, "unavailable")


def test_variants_without_available_never_read_as_unavailable(db: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)
    assert shop.product is not None
    for variant in shop.product["variants"]:
        del variant["available"]

    refresh_product(db, product_id)

    assert stored(db, product_id)[:2] == (12850, "available")


@pytest.mark.parametrize(
    "change",
    [
        {"available": None},
        {"available": "true"},
        {"price_min": "128.50"},
        {"price_min": -1},
        {"id": "1001"},
        {"id": True},
    ],
)
def test_an_answer_that_does_not_parse_writes_nothing(
    db: Connection, shop: FakeShop, change: dict[str, JsonValue]
) -> None:
    product_id = add_product(db)
    assert shop.product is not None
    shop.product.update(change)

    assert refresh_product(db, product_id) == Refresh.SKIPPED
    assert stored(db, product_id) == (9900, "unavailable", None)


def test_an_answer_without_availability_writes_nothing(db: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)
    assert shop.product is not None
    del shop.product["available"]

    assert refresh_product(db, product_id) == Refresh.SKIPPED
    assert stored(db, product_id) == (9900, "unavailable", None)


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


def test_import_and_refresh_share_one_throttle_per_store() -> None:
    clock = FakeClock()
    throttles = DomainThrottles(shopify.MIN_REQUEST_INTERVAL, clock=clock, sleep=clock.sleep)
    import_pacer = throttles.for_domain("shop.example.com")

    import_pacer.wait()
    throttles.wait("shop.example.com")
    import_pacer.wait()

    assert clock.slept == [pytest.approx(shopify.MIN_REQUEST_INTERVAL)] * 2


def test_the_importer_paces_with_the_shared_throttles(
    db: Connection, shop: FakeShop, monkeypatch: pytest.MonkeyPatch
) -> None:
    waited: list[str] = []

    class Recording(DomainThrottles):
        def wait(self, domain: str) -> None:
            waited.append(domain)

    monkeypatch.setattr(shopify, "THROTTLES", Recording(0))
    product_id = add_product(db)
    source_id = db.execute("select source_id from products where id = %s", (product_id,)).fetchone()
    assert source_id is not None

    with pytest.raises(PermanentJobError):
        importer.import_source(db, source_id[0])

    assert waited == ["shop.example.com"]


def test_the_worker_refresher_refreshes_on_its_own_connections(
    db: Connection, database_url: str, shop: FakeShop
) -> None:
    product_id = add_product(db)

    assert refresher(Settings(database_url=database_url))(product_id) == Refresh.UPDATED

    assert stored(db, product_id)[:2] == (12850, "available")


def test_the_worker_refresher_waits_on_the_store_with_no_connection_open(
    db: Connection, database_url: str, shop: FakeShop, monkeypatch: pytest.MonkeyPatch
) -> None:
    product_id = add_product(db)
    open_while_waiting: list[int] = []

    class Counting(DomainThrottles):
        def wait(self, domain: str) -> None:
            row = db.execute(
                "select count(*) from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid()"
            ).fetchone()
            assert row is not None
            open_while_waiting.append(row[0])

    monkeypatch.setattr(shopify, "THROTTLES", Counting(0))

    refresher(Settings(database_url=database_url))(product_id)

    assert open_while_waiting == [0]


def test_a_429_skips_the_refresh_writes_nothing_and_pauses_the_store(db: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)
    shop.status = 429

    assert refresh_product(db, product_id) == Refresh.SKIPPED
    shop.status = 200
    assert refresh_product(db, product_id) == Refresh.SKIPPED

    assert len(shop.requests) == 1
    assert stored(db, product_id) == (9900, "unavailable", None)


def test_without_retry_after_the_pause_lasts_15_minutes(db: Connection, shop: FakeShop, pause_clock: FakeClock) -> None:
    product_id = add_product(db)
    shop.status = 429
    refresh_product(db, product_id)
    shop.status = 200

    pause_clock.now += DEFAULT_PAUSE_SECONDS - 1
    assert refresh_product(db, product_id) == Refresh.SKIPPED
    pause_clock.now += 2
    assert refresh_product(db, product_id) == Refresh.UPDATED

    assert DEFAULT_PAUSE_SECONDS == 15 * 60
    assert len(shop.requests) == 2


@pytest.mark.parametrize(
    ("retry_after", "seconds"),
    [
        ("120", 120),
        ("Wed, 23 Dec 2026 12:05:00 GMT", 300),
        ("0", DEFAULT_PAUSE_SECONDS),
        ("soon", DEFAULT_PAUSE_SECONDS),
        ("Wed, 23 Dec 2026 11:00:00 GMT", DEFAULT_PAUSE_SECONDS),
        ("999999", MAX_PAUSE_SECONDS),
    ],
)
def test_the_pause_honors_retry_after(
    db: Connection, shop: FakeShop, pause_clock: FakeClock, retry_after: str, seconds: float
) -> None:
    product_id = add_product(db)
    shop.status = 429
    shop.headers = {"Retry-After": retry_after}
    refresh_product(db, product_id)
    shop.status = 200

    pause_clock.now += seconds - 1
    assert refresh_product(db, product_id) == Refresh.SKIPPED
    pause_clock.now += 2
    assert refresh_product(db, product_id) == Refresh.UPDATED


def test_a_pause_covers_only_its_store() -> None:
    clock = FakeClock()
    pauses = StorePauses(clock=clock, now=lambda: WALL_NOW)

    pauses.pause("shop.example.com", "60")

    assert pauses.is_paused("SHOP.example.com")
    assert not pauses.is_paused("other.example.com")
    clock.now += 61
    assert not pauses.is_paused("shop.example.com")


def test_a_refresh_job_hitting_429_is_done_without_a_retry(
    db: Connection, lock_conn: Connection, shop: FakeShop
) -> None:
    product_id = add_product(db)
    shop.status = 429
    enqueue(db, refresh.JOB_KIND, {"product_id": str(product_id)})

    run_once(db, lock_conn, HANDLERS)

    assert db.execute("select status from jobs").fetchone() == ("done",)
    assert stored(db, product_id) == (9900, "unavailable", None)


def test_a_refresh_job_for_a_paused_store_is_done_without_asking_it(
    db: Connection, lock_conn: Connection, shop: FakeShop
) -> None:
    product_id = add_product(db)
    refresh.PAUSES.pause("shop.example.com", None)
    enqueue(db, refresh.JOB_KIND, {"product_id": str(product_id)})

    run_once(db, lock_conn, HANDLERS)

    assert db.execute("select status from jobs").fetchone() == ("done",)
    assert shop.requests == []
    assert stored(db, product_id) == (9900, "unavailable", None)


@pytest.mark.usefixtures("in_production")
@pytest.mark.parametrize("location", ["https://10.0.0.5/", "/products/wool-overshirt.js"])
def test_a_refresh_job_redirected_somewhere_unsafe_or_forever_fails_permanently(
    db: Connection, lock_conn: Connection, shop: FakeShop, location: str
) -> None:
    shop.status = 302
    shop.headers = {"Location": location}
    product_id = add_product(db)
    enqueue(db, refresh.JOB_KIND, {"product_id": str(product_id)})

    run_once(db, lock_conn, HANDLERS)

    row = db.execute("select status, attempts, error from jobs").fetchone()
    assert row is not None
    assert row[:2] == ("failed", 1)
    assert "can't be refreshed" in row[2]


def test_the_worker_refresher_skips_a_paused_store(db: Connection, database_url: str, shop: FakeShop) -> None:
    product_id = add_product(db)
    refresh.PAUSES.pause("shop.example.com", None)

    assert refresher(Settings(database_url=database_url))(product_id) == Refresh.SKIPPED

    assert shop.requests == []
    assert stored(db, product_id) == (9900, "unavailable", None)


def test_the_nightly_import_is_not_paused(db: Connection, shop: FakeShop) -> None:
    product_id = add_product(db)
    source_id = db.execute("select source_id from products where id = %s", (product_id,)).fetchone()
    assert source_id is not None
    refresh.PAUSES.pause("shop.example.com", None)

    with pytest.raises(PermanentJobError):
        importer.import_source(db, source_id[0])

    assert [request.url.path for request in shop.requests] == ["/meta.json"]
