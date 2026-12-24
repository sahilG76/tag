import json
from collections.abc import Iterator
from pathlib import Path
from uuid import UUID

import httpx
import pytest
from psycopg import Connection
from pydantic import JsonValue

from tag_pipeline import importer, shopify
from tag_pipeline.admin import sources
from tag_pipeline.admin.sources import NewSource
from tag_pipeline.cron import enqueue_imports
from tag_pipeline.handlers import HANDLERS
from tag_pipeline.jobs import PermanentJobError, enqueue
from tag_pipeline.worker import run_once

FIXTURE = json.loads((Path(__file__).parent / "fixtures" / "shopify_products.json").read_text())


class FakeStore:
    def __init__(self, products: list[object]) -> None:
        self.products = products
        self.requests: list[httpx.Request] = []

    def __call__(self, request: httpx.Request) -> httpx.Response:
        self.requests.append(request)
        if request.url.path == "/meta.json":
            return httpx.Response(200, json={"currency": "USD"})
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
    assert [request.url.path for request in store.requests] == ["/meta.json", "/products.json"]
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
    real_fetch = shopify.fetch_products

    def fetch_then_pause(http: httpx.Client, domain: str, throttle: shopify.Throttle) -> Iterator[dict[str, object]]:
        yield from real_fetch(http, domain, throttle)
        sources.set_status(db, source_id, "paused")

    monkeypatch.setattr(shopify, "fetch_products", fetch_then_pause)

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
