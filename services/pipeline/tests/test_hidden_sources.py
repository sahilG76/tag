from collections.abc import Callable, Iterator
from datetime import date
from typing import Any
from uuid import UUID, uuid7

import httpx
import pytest
from psycopg import Connection
from psycopg.types.json import Jsonb

from tag_pipeline import (
    handlers,
    hidden_images,
    images,
    import_health,
    labeling,
    shopify,
    spot_check,
    storage,
    store_cap,
)
from tag_pipeline.admin import sources
from tag_pipeline.admin.sources import NewSource, SourceHiddenError, SourceNotFoundError
from tag_pipeline.cron import enqueue_imports, enqueue_today
from tag_pipeline.hidden_images import LIST_KEY, HiddenImages, build_list
from tag_pipeline.importer import import_source
from tag_pipeline.refresh import NotRefreshableError, refresh_product
from tag_pipeline.worker import run_once

pytestmark = pytest.mark.usefixtures("in_production")

FEED = {
    "id": 1,
    "title": "Coat",
    "handle": "coat",
    "body_html": "A coat",
    "product_type": "Coats",
    "tags": [],
    "images": [{"src": "https://cdn.example.com/1.jpg", "width": 1000, "height": 1000}],
    "variants": [{"id": 1, "price": "10.00", "available": True}],
}


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    conn.execute("truncate sources cascade")
    yield conn


@pytest.fixture
def requests(monkeypatch: pytest.MonkeyPatch) -> list[str]:
    seen: list[str] = []

    def refuse(request: httpx.Request) -> httpx.Response:
        seen.append(str(request.url))
        return httpx.Response(500)

    for module in (shopify, images):
        real = module.client
        monkeypatch.setattr(module, "client", lambda transport=None, real=real: real(httpx.MockTransport(refuse)))
    return seen


def add_source(db: Connection, name: str) -> UUID:
    return sources.add_source(db, NewSource(kind="shopify", name=name, domain=f"{name.lower()}.example.com")).id


def add_product(db: Connection, source_id: UUID, **fields: Any) -> UUID:
    product_id = uuid7()
    values: dict[str, Any] = {
        "id": product_id,
        "source_id": source_id,
        "external_id": str(product_id),
        "handle": "coat",
        "title": "Coat",
        "store_name": "Store",
        "url": "https://store.example.com/products/coat",
        "price_cents": 5000,
        "currency": "USD",
        "content_hash": "hash",
        "source_images": Jsonb([{"url": "https://cdn.example.com/1.jpg", "width": 1000, "height": 1000}]),
        "text_imported_at": "now",
        **fields,
    }
    names = ", ".join(values)
    db.execute(f"insert into products ({names}) values ({', '.join(f'%({name})s' for name in values)})", values)
    return product_id


def key(letter: str) -> str:
    return f"p/{letter * 64}"


def snapshot(db: Connection) -> list[tuple[Any, ...]]:
    return db.execute(
        "select p.*, s.status from products p join sources s on s.id = p.source_id order by p.id"
    ).fetchall()


def test_hide_then_show_changes_no_product_and_keeps_pause(db: Connection) -> None:
    source_id = add_source(db, "Brand")
    add_product(db, source_id, image_key=key("a"))
    add_product(db, source_id, listed=False)
    sources.set_status(db, source_id, "paused")
    before = snapshot(db)

    sources.set_hidden(db, source_id, hidden=True)
    [hidden] = sources.list_sources(db)
    store_cap.enforce_all(db)
    sources.set_hidden(db, source_id, hidden=True)
    [again] = sources.list_sources(db)
    sources.set_hidden(db, source_id, hidden=False)
    [shown] = sources.list_sources(db)

    assert hidden.hidden_at is not None
    assert again.hidden_at == hidden.hidden_at
    assert (shown.hidden_at, shown.status) == (None, "paused")
    assert snapshot(db) == before


def test_hiding_a_missing_source_queues_nothing(db: Connection) -> None:
    with pytest.raises(SourceNotFoundError):
        sources.set_hidden(db, uuid7(), hidden=True)
    assert db.execute("select count(*) from jobs").fetchone() == (0,)


def test_the_store_cap_leaves_a_hidden_brand_as_it_was(db: Connection, tag_product: Callable[[UUID], None]) -> None:
    source_id = add_source(db, "Brand")
    tagged = add_product(db, source_id, listed=False)
    tag_product(tagged)
    sources.set_hidden(db, source_id, hidden=True)

    store_cap.enforce_all(db)
    assert db.execute("select listed from products").fetchall() == [(False,)]

    sources.set_hidden(db, source_id, hidden=False)
    store_cap.enforce_all(db)
    assert db.execute("select listed from products").fetchall() == [(True,)]


def test_a_hidden_brand_is_not_imported(db: Connection, requests: list[str]) -> None:
    source_id = add_source(db, "Brand")
    sources.set_hidden(db, source_id, hidden=True)

    assert import_source(db, source_id) is None
    assert enqueue_imports(db) == []
    with pytest.raises(SourceHiddenError):
        sources.import_now(db, source_id)
    assert requests == []

    sources.set_hidden(db, source_id, hidden=False)
    assert len(enqueue_imports(db)) == 1


def test_a_brand_hidden_during_its_import_is_not_written(db: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    source_id = add_source(db, "Brand")

    def pages(*_: object) -> Iterator[list[dict[str, object]]]:
        yield [FEED]
        sources.set_hidden(db, source_id, hidden=True)

    monkeypatch.setattr(shopify, "fetch_meta", lambda *_: shopify.StoreMeta("USD", None, None))
    monkeypatch.setattr(shopify, "has_shipping_policy", lambda *_: None)
    monkeypatch.setattr(shopify, "fetch_pages", pages)

    assert import_source(db, source_id) is None
    assert snapshot(db) == []

    sources.set_hidden(db, source_id, hidden=False)
    monkeypatch.setattr(shopify, "fetch_pages", lambda *_: iter([[FEED]]))
    assert import_source(db, source_id) is not None
    assert len(snapshot(db)) == 1


def test_a_hidden_brand_is_not_refreshed(db: Connection, requests: list[str]) -> None:
    source_id = add_source(db, "Brand")
    product_id = add_product(db, source_id)
    sources.set_hidden(db, source_id, hidden=True)

    with pytest.raises(NotRefreshableError, match="hidden"):
        refresh_product(db, product_id)
    assert requests == []


def test_a_hidden_brand_is_not_labeled(db: Connection) -> None:
    hidden, shown = add_source(db, "Hidden"), add_source(db, "Shown")
    waiting, other = add_product(db, hidden), add_product(db, shown)
    sources.set_hidden(db, hidden, hidden=True)

    assert [product.id for product in labeling.pending_products(db, 10)] == [other]

    sources.set_hidden(db, hidden, hidden=False)
    assert {product.id for product in labeling.pending_products(db, 10)} == {waiting, other}


def test_a_hidden_brands_photos_are_not_copied(db: Connection, requests: list[str]) -> None:
    source_id = add_source(db, "Brand")
    add_product(db, source_id)
    sources.set_hidden(db, source_id, hidden=True)

    report = images.copy_batch(db, MemoryStore())

    assert (report.copied, report.failed, report.deferred, report.next) == (0, 0, 0, None)
    assert requests == []


def test_admin_pages_leave_a_hidden_brand_out(db: Connection) -> None:
    source_id = add_source(db, "Brand")
    add_product(db, source_id, label_version=1)
    assert len(spot_check.sample(db, 10, "seed")) == len(spot_check.brands(db)) == 1

    sources.set_hidden(db, source_id, hidden=True)

    assert spot_check.sample(db, 10, "seed") == []
    assert spot_check.brands(db) == []
    counts = import_health.product_counts(db)[source_id]
    assert (counts.shown, counts.hidden, counts.labeled) == (0, 1, 0)


class MemoryStore:
    def __init__(self) -> None:
        self.objects: dict[str, bytes] = {}
        self.broken = False

    def exists(self, key: str) -> bool:
        return key in self.objects

    def put(self, key: str, body: bytes, **_: str) -> None:
        self.objects[key] = body

    def get(self, key: str) -> bytes | None:
        if self.broken:
            raise RuntimeError("bucket down")
        return self.objects.get(key)

    def delete(self, keys: object) -> None:
        raise AssertionError("no photo is deleted")


def test_the_list_has_only_photos_no_shown_brand_uses(db: Connection) -> None:
    hidden, shown = add_source(db, "Hidden"), add_source(db, "Shown")
    product_id = add_product(db, hidden, image_key=key("a"))
    db.execute(
        "insert into product_images (product_id, position, key, w, h) values (%s, 1, %s, 9, 9), (%s, 2, %s, 9, 9)",
        (product_id, key("b"), product_id, key("c")),
    )
    add_product(db, shown, image_key=key("c"))
    assert build_list(db) == b""

    sources.set_hidden(db, hidden, hidden=True)

    assert build_list(db).decode().split() == [key("a"), key("b")]


def test_hiding_and_showing_update_the_list_and_keep_every_photo(
    db: Connection, lock_conn: Connection, monkeypatch: pytest.MonkeyPatch
) -> None:
    store = MemoryStore()
    monkeypatch.setattr(storage.BucketSettings, "from_env", classmethod(lambda cls: None))
    monkeypatch.setattr(handlers, "S3Store", lambda settings: store)
    source_id = add_source(db, "Brand")
    add_product(db, source_id, image_key=key("a"))
    db.execute("truncate stored_images")
    db.execute("insert into stored_images (key, last_used_at) values (%s, now() - interval '200 days')", (key("a"),))

    sources.set_hidden(db, source_id, hidden=True)
    assert run_once(db, lock_conn)
    assert store.objects[LIST_KEY] == key("a").encode()
    assert images.prune(db, store) == 0

    sources.set_hidden(db, source_id, hidden=False)
    assert run_once(db, lock_conn)
    assert store.objects[LIST_KEY] == b""


def test_each_change_queues_its_own_update(db: Connection) -> None:
    source_id = add_source(db, "Brand")
    sources.set_hidden(db, source_id, hidden=True)
    db.execute("update jobs set status = 'running'")
    sources.set_hidden(db, source_id, hidden=False)

    assert db.execute("select kind, status from jobs order by id").fetchall() == [
        (hidden_images.JOB_KIND, "running"),
        (hidden_images.JOB_KIND, "queued"),
    ]


def test_the_cron_updates_the_list_after_photos_are_copied(db: Connection) -> None:
    enqueue_today(db, date(2026, 12, 31))

    kinds = [kind for (kind,) in db.execute("select kind from jobs order by id")]
    assert kinds.index(hidden_images.JOB_KIND) == kinds.index(images.COPY_JOB_KIND) + 1


def test_the_reader_reloads_each_minute_and_survives_a_broken_bucket() -> None:
    now = 0.0
    store = MemoryStore()
    hidden = HiddenImages(store, clock=lambda: now)
    assert key("a") not in hidden

    store.objects[LIST_KEY] = key("a").encode()
    assert key("a") not in hidden
    now = 61.0
    assert key("a") in hidden
    store.broken = True
    now = 200.0
    assert key("a") in hidden


def test_the_reader_fails_until_it_has_a_list() -> None:
    store = MemoryStore()
    store.broken = True

    with pytest.raises(RuntimeError):
        _ = key("a") in HiddenImages(store)
