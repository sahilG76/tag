import json
from collections.abc import Callable, Iterator
from pathlib import Path
from uuid import UUID

import httpx
import pytest
from psycopg import Connection
from pydantic import JsonValue

from tag_pipeline import config, importer, shopify
from tag_pipeline.admin import sources
from tag_pipeline.admin.sources import NewSource
from tag_pipeline.cron import enqueue_imports
from tag_pipeline.handlers import HANDLERS
from tag_pipeline.jobs import PermanentJobError, enqueue
from tag_pipeline.worker import run_once

pytestmark = pytest.mark.usefixtures("in_production")

FIXTURE = json.loads((Path(__file__).parent / "fixtures" / "shopify_products.json").read_text())


class FakeStore:
    def __init__(self, products: list[object]) -> None:
        self.products = products
        self.requests: list[httpx.Request] = []
        self.meta: dict[str, object] = {"id": 2147483999, "country": "US", "currency": "USD"}
        self.policy_status = 200

    def __call__(self, request: httpx.Request) -> httpx.Response:
        self.requests.append(request)
        if request.url.path == "/meta.json":
            return httpx.Response(200, json=self.meta)
        if request.url.path == "/policies/shipping-policy":
            return httpx.Response(self.policy_status)
        page = int(request.url.params["page"])
        return httpx.Response(200, json={"products": self.products if page == 1 else []})


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    conn.execute("truncate sources cascade")
    yield conn


@pytest.fixture
def store(monkeypatch: pytest.MonkeyPatch) -> FakeStore:
    fake = FakeStore(FIXTURE["products"])
    real_client = shopify.client
    monkeypatch.setattr(shopify, "client", lambda transport=None: real_client(httpx.MockTransport(fake)))
    monkeypatch.setattr(shopify, "THROTTLES", shopify.DomainThrottles(0))
    return fake


def add(db: Connection, kind: str = "shopify", name: str = "Example Goods", domain: str = "shop.example.com") -> UUID:
    feed_url = "https://feeds.example.com/x.csv" if kind == "affiliate" else None
    source = NewSource.model_validate({"kind": kind, "name": name, "domain": domain, "feed_url": feed_url})
    return sources.add_source(db, source).id


def listed(db: Connection) -> list[tuple[str, bool]]:
    return [(row[0], row[1]) for row in db.execute("select external_id, listed from products order by external_id")]


def test_imports_a_shopify_source(db: Connection, store: FakeStore) -> None:
    report = importer.import_source(db, add(db))

    assert report is not None
    assert (report.seen, report.inserted, report.invalid) == (3, 3, 1)
    assert listed(db) == [("1001", True), ("1002", True), ("1003", False)]
    assert [request.url.path for request in store.requests] == [
        "/meta.json",
        "/products.json",
        "/policies/shipping-policy",
    ]
    row = db.execute("select price_cents, currency, department, url from products where external_id = '1001'")
    assert row.fetchone() == (12850, "USD", ["men"], "https://shop.example.com/products/wool-overshirt")


def test_a_reimport_of_the_same_feed_changes_nothing(db: Connection, store: FakeStore) -> None:
    source_id = add(db)
    importer.import_source(db, source_id)

    report = importer.import_source(db, source_id)

    assert report is not None
    assert (report.inserted, report.changed, report.unavailable) == (0, 0, 0)


def test_a_paused_source_is_skipped_without_fetching(db: Connection, store: FakeStore) -> None:
    source_id = add(db)
    sources.set_status(db, source_id, "paused")

    assert importer.import_source(db, source_id) is None
    assert store.requests == []
    assert listed(db) == []


def test_a_source_paused_during_the_fetch_is_not_written(
    db: Connection, store: FakeStore, monkeypatch: pytest.MonkeyPatch
) -> None:
    source_id = add(db)
    real_fetch = shopify.fetch_pages

    def fetch_then_pause(
        http: httpx.Client, domain: str, throttle: shopify.Throttle
    ) -> Iterator[list[dict[str, object]]]:
        yield from real_fetch(http, domain, throttle)
        sources.set_status(db, source_id, "paused")

    monkeypatch.setattr(shopify, "fetch_pages", fetch_then_pause)

    assert importer.import_source(db, source_id) is None
    assert listed(db) == []


def test_a_missing_source_fails_permanently(db: Connection, store: FakeStore) -> None:
    with pytest.raises(PermanentJobError, match="does not exist"):
        importer.import_source(db, UUID(int=1))


def test_an_affiliate_source_fails_permanently(db: Connection, store: FakeStore) -> None:
    with pytest.raises(PermanentJobError, match="only shopify"):
        importer.import_source(db, add(db, kind="affiliate"))
    assert store.requests == []


def test_the_worker_runs_an_import_now_job(db: Connection, lock_conn: Connection, store: FakeStore) -> None:
    source_id = add(db)
    sources.import_now(db, source_id)

    assert run_once(db, lock_conn)

    assert db.execute("select status, error from jobs").fetchone() == ("done", None)
    assert len(listed(db)) == 3


def test_the_worker_skips_a_source_paused_after_its_job_was_queued(
    db: Connection, lock_conn: Connection, store: FakeStore
) -> None:
    source_id = add(db)
    sources.import_now(db, source_id)
    sources.set_status(db, source_id, "paused")

    assert run_once(db, lock_conn)

    assert db.execute("select status from jobs").fetchone() == ("done",)
    assert store.requests == []
    assert listed(db) == []


@pytest.mark.parametrize("payload", [{}, {"source_id": "nope"}, {"source_id": None}])
def test_a_bad_payload_fails_without_retrying(db: Connection, lock_conn: Connection, payload: JsonValue) -> None:
    enqueue(db, "import_source", payload)

    assert run_once(db, lock_conn)

    status, error = db.execute("select status, error from jobs").fetchone() or (None, None)
    assert status == "failed"
    assert "source_id" in (error or "")


def test_import_source_is_a_registered_handler() -> None:
    assert sources.IMPORT_JOB_KIND in HANDLERS


def test_the_cron_enqueues_each_active_shopify_source_once(db: Connection) -> None:
    active = add(db, name="Active", domain="active.example.com")
    paused = add(db, name="Paused", domain="paused.example.com")
    sources.set_status(db, paused, "paused")
    add(db, kind="affiliate", name="Affiliate", domain="affiliate.example.com")

    first = enqueue_imports(db)

    assert len(first) == 1
    assert db.execute("select payload ->> 'source_id' from jobs").fetchall() == [(str(active),)]
    assert enqueue_imports(db) == []


def test_a_price_beyond_the_integer_column_is_stored_unlisted(db: Connection, store: FakeStore) -> None:
    store.products = [
        {**FIXTURE["products"][0], "variants": [{"price": "150000000.00", "available": True}]},
        FIXTURE["products"][1],
    ]

    report = importer.import_source(db, add(db))

    assert report is not None
    assert report.invalid == 1
    assert listed(db) == [("1001", False), ("1002", True)]


def test_a_product_that_does_not_parse_is_stored_unlisted(db: Connection, store: FakeStore) -> None:
    store.products = [{**FIXTURE["products"][0], "variants": ["garbage"]}, FIXTURE["products"][1]]

    report = importer.import_source(db, add(db))

    assert report is not None
    assert report.invalid == 1
    assert listed(db) == [("1001", False), ("1002", True)]


def respond(store: FakeStore, monkeypatch: pytest.MonkeyPatch, path: str, response: httpx.Response) -> None:
    real = FakeStore.__call__

    def answer(self: FakeStore, request: httpx.Request) -> httpx.Response:
        if request.url.path == path:
            self.requests.append(request)
            return response
        return real(self, request)

    monkeypatch.setattr(FakeStore, "__call__", answer)


@pytest.mark.parametrize(
    ("path", "response"),
    [
        ("/products.json", httpx.Response(404)),
        ("/products.json", httpx.Response(403)),
        ("/products.json", httpx.Response(200, text="<html>Password required</html>")),
        ("/meta.json", httpx.Response(200, json={"name": "No currency"})),
        ("/products.json", httpx.Response(200, json={"products": []})),
    ],
)
def test_feed_failures_that_retrying_wont_fix_are_permanent(
    db: Connection, store: FakeStore, monkeypatch: pytest.MonkeyPatch, path: str, response: httpx.Response
) -> None:
    respond(store, monkeypatch, path, response)

    with pytest.raises(PermanentJobError):
        importer.import_source(db, add(db))


def store_facts(db: Connection) -> tuple[object, ...] | None:
    return db.execute("select shop_id, country, currency, has_shipping_policy from sources").fetchone()


def test_an_import_saves_what_the_store_says_about_itself(db: Connection, store: FakeStore) -> None:
    source_id = add(db)
    assert store_facts(db) == (None, None, None, None)

    importer.import_source(db, source_id)

    assert store_facts(db) == ("2147483999", "US", "USD", True)


def test_an_answer_missing_later_keeps_the_last_one(db: Connection, store: FakeStore) -> None:
    source_id = add(db)
    importer.import_source(db, source_id)
    store.meta = {"currency": "CAD"}
    store.policy_status = 429

    importer.import_source(db, source_id)

    assert store_facts(db) == ("2147483999", "US", "CAD", True)


def test_a_store_without_a_policy_page_still_imports(db: Connection, store: FakeStore) -> None:
    store.policy_status = 404

    assert importer.import_source(db, add(db)) is not None
    assert store_facts(db) == ("2147483999", "US", "USD", False)


def test_every_import_request_waits_on_the_stores_throttle(
    db: Connection, store: FakeStore, monkeypatch: pytest.MonkeyPatch
) -> None:
    waits: list[str] = []
    monkeypatch.setattr(shopify.THROTTLES, "wait", waits.append)

    importer.import_source(db, add(db))

    assert waits == ["shop.example.com"] * len(store.requests)


@pytest.mark.parametrize("location", ["https://10.0.0.5/", "http://shop.example.com/", "/products.json?page=1"])
def test_an_unsafe_or_endless_redirect_is_permanent(
    db: Connection, store: FakeStore, monkeypatch: pytest.MonkeyPatch, location: str
) -> None:
    respond(store, monkeypatch, "/products.json", httpx.Response(302, headers={"Location": location}))

    with pytest.raises(PermanentJobError):
        importer.import_source(db, add(db))


def test_too_many_pages_is_permanent(db: Connection, store: FakeStore, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(shopify, "PAGE_SIZE", 1)
    monkeypatch.setattr(shopify, "MAX_PAGES", 2)
    respond(store, monkeypatch, "/products.json", httpx.Response(200, json={"products": [{"id": 1}]}))

    with pytest.raises(PermanentJobError, match="pages"):
        importer.import_source(db, add(db))


@pytest.mark.parametrize("status", [429, 500, 503])
def test_rate_limits_and_server_errors_are_retried(
    db: Connection, store: FakeStore, monkeypatch: pytest.MonkeyPatch, status: int
) -> None:
    respond(store, monkeypatch, "/products.json", httpx.Response(status))

    with pytest.raises(httpx.HTTPStatusError):
        importer.import_source(db, add(db))


def test_each_written_run_is_recorded(db: Connection, store: FakeStore) -> None:
    source_id = add(db)
    importer.import_source(db, source_id)
    store.products = FIXTURE["products"][:2]
    importer.import_source(db, source_id)

    runs = db.execute(
        """
        select source_id, seen, dropped, inserted, changed, invalid, unavailable, started_at <= finished_at
        from import_runs order by finished_at
        """
    ).fetchall()
    assert runs == [(source_id, 3, 1, 3, 0, 1, 0, True), (source_id, 2, 0, 0, 0, 0, 0, True)]


def test_a_skipped_or_failed_run_is_not_recorded(db: Connection, store: FakeStore) -> None:
    paused = add(db, name="Paused", domain="paused.example.com")
    sources.set_status(db, paused, "paused")
    importer.import_source(db, paused)
    store.products = []
    with pytest.raises(PermanentJobError):
        importer.import_source(db, add(db))

    assert db.execute("select count(*) from import_runs").fetchone() == (0,)


def test_a_run_that_cannot_be_recorded_writes_nothing(db: Connection, store: FakeStore) -> None:
    source_id = add(db)
    db.execute(
        """
        create function refuse_import_run() returns trigger language plpgsql as $$
        begin raise exception 'import_runs refused'; end $$;
        create trigger refuse_import_run before insert on import_runs execute function refuse_import_run();
        """
    )
    try:
        with pytest.raises(Exception, match="import_runs refused"):
            importer.import_source(db, source_id)
    finally:
        db.execute("drop trigger refuse_import_run on import_runs; drop function refuse_import_run()")

    assert listed(db) == []
    assert db.execute("select last_import_at from sources where id = %s", (source_id,)).fetchone() == (None,)


def raw_product(number: int, *, available: bool = True) -> dict[str, object]:
    return {
        "id": number,
        "title": f"Product {number}",
        "handle": f"product-{number}",
        "variants": [{"price": "20.00", "available": available}],
        "images": [{"src": f"https://cdn.example.com/{number}.jpg"}],
    }


@pytest.fixture
def paged(store: FakeStore, monkeypatch: pytest.MonkeyPatch) -> FakeStore:
    def answer(self: FakeStore, request: httpx.Request) -> httpx.Response:
        self.requests.append(request)
        if request.url.path == "/meta.json":
            return httpx.Response(200, json={"currency": "USD"})
        if request.url.path == "/policies/shipping-policy":
            return httpx.Response(404)
        start = (int(request.url.params["page"]) - 1) * 2
        return httpx.Response(200, json={"products": self.products[start : start + 2]})

    monkeypatch.setattr(FakeStore, "__call__", answer)
    monkeypatch.setattr(shopify, "PAGE_SIZE", 2)
    monkeypatch.setattr(config, "STORE_PRODUCT_CAP", 3)
    return store


def shown(db: Connection) -> set[int]:
    return {int(external_id) for external_id, is_listed in listed(db) if is_listed}


def pages_read(store: FakeStore) -> list[str]:
    return [request.url.params["page"] for request in store.requests if request.url.path == "/products.json"]


def test_reading_stops_once_the_cap_can_be_filled(db: Connection, paged: FakeStore) -> None:
    paged.products = [raw_product(9), raw_product(8, available=False), *(raw_product(n) for n in range(7, 0, -1))]

    importer.import_source(db, add(db))

    assert pages_read(paged) == ["1", "2"]
    assert shown(db) == {9, 7, 6}
    assert listed(db) == [("6", True), ("7", True), ("8", False), ("9", True)]


def test_a_partial_read_never_marks_unread_products_unavailable(
    db: Connection, paged: FakeStore, monkeypatch: pytest.MonkeyPatch
) -> None:
    source_id = add(db)
    paged.products = [raw_product(n) for n in range(9, 0, -1)]
    with monkeypatch.context() as patch:
        patch.setattr(config, "STORE_PRODUCT_CAP", 100)
        importer.import_source(db, source_id)
    assert len(shown(db)) == 9

    for _ in range(3):
        importer.import_source(db, source_id)

    assert shown(db) == {9, 8, 7}
    assert db.execute("select count(*) from products where availability = 'available'").fetchone() == (9,)

    paged.products = [raw_product(9)]
    report = importer.import_source(db, source_id)

    assert report is not None
    assert report.unavailable == 0


def test_raising_the_cap_brings_hidden_products_back(
    db: Connection, paged: FakeStore, monkeypatch: pytest.MonkeyPatch
) -> None:
    source_id = add(db)
    paged.products = [raw_product(n) for n in range(9, 0, -1)]
    importer.import_source(db, source_id)

    monkeypatch.setattr(config, "STORE_PRODUCT_CAP", 5)
    importer.import_source(db, source_id)

    assert shown(db) == {9, 8, 7, 6, 5}


def test_a_new_product_replaces_only_the_oldest_shown_one(db: Connection, paged: FakeStore) -> None:
    source_id = add(db)
    paged.products = [raw_product(n) for n in range(9, 0, -1)]
    importer.import_source(db, source_id)
    importer.import_source(db, source_id)
    assert shown(db) == {9, 8, 7}

    paged.products = [raw_product(10), *paged.products]
    importer.import_source(db, source_id)

    assert shown(db) == {10, 9, 8}


def test_tagged_products_stay_and_take_places_first(
    db: Connection, paged: FakeStore, tag_product: Callable[[UUID], None]
) -> None:
    source_id = add(db)
    paged.products = [raw_product(n) for n in range(9, 0, -1)]
    importer.import_source(db, source_id)
    row = db.execute("select id from products where external_id = '7'").fetchone()
    assert row is not None
    tag_product(row[0])
    paged.products = [raw_product(12), raw_product(11), raw_product(10), *paged.products]

    importer.import_source(db, source_id)

    assert shown(db) == {12, 11, 7}
