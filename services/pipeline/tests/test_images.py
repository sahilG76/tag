import hashlib
import threading
import time
from collections import Counter
from collections.abc import Callable, Iterator, Sequence
from contextlib import contextmanager
from io import BytesIO
from typing import Any
from uuid import UUID

import httpx
import pytest
from PIL import Image
from psycopg import Connection
from psycopg.rows import dict_row

from tag_pipeline import images, store_client
from tag_pipeline.catalog import FeedImage, FeedProduct, write_feed


class FakeStore:
    def __init__(self) -> None:
        self.objects: dict[str, bytes] = {}
        self.puts: list[str] = []

    def exists(self, key: str) -> bool:
        return key in self.objects

    def put(self, key: str, body: bytes) -> None:
        self.puts.append(key)
        self.objects[key] = body

    def get(self, key: str) -> bytes | None:
        return self.objects.get(key)

    def delete(self, keys: Sequence[str]) -> None:
        for key in keys:
            self.objects.pop(key, None)


def photo(
    width: int, height: int, color: tuple[int, int, int] = (200, 40, 40), orientation: int | None = None
) -> bytes:
    image = Image.new("RGB", (width, height), color)
    out = BytesIO()
    exif = Image.Exif()
    if orientation is not None:
        exif[0x0112] = orientation
    image.save(out, "JPEG", exif=exif)
    return out.getvalue()


def webp_size(body: bytes) -> tuple[int, int]:
    with Image.open(BytesIO(body)) as image:
        assert image.format == "WEBP"
        return image.size


def key_of(body: bytes) -> str:
    return f"p/{hashlib.sha256(body).hexdigest()}"


class Redirect(str):
    pass


class Shop:
    def __init__(self) -> None:
        self.files: dict[str, bytes | int | Redirect | Exception] = {}
        self.requests: list[str] = []

    def transport(self) -> httpx.MockTransport:
        def handle(request: httpx.Request) -> httpx.Response:
            url = str(request.url)
            self.requests.append(url)
            found = self.files.get(url, 404)
            if isinstance(found, Exception):
                raise found
            if isinstance(found, Redirect):
                return httpx.Response(302, headers={"Location": found})
            if isinstance(found, int):
                return httpx.Response(found)
            return httpx.Response(200, content=found, headers={"Content-Type": "image/jpeg"})

        return httpx.MockTransport(handle)


ADDRESSES = {
    "private.example.com": ["10.0.0.5"],
    "loopback.example.com": ["127.0.0.1"],
    "metadata.example.com": ["169.254.169.254"],
    "mixed.example.com": ["93.184.216.34", "fd12::1"],
    "mapped.example.com": ["::ffff:10.0.0.5"],
}


@pytest.fixture(autouse=True)
def dns(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(store_client, "_resolve", lambda host: ADDRESSES.get(host, ["93.184.216.34"]))


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    conn.execute("truncate sources, stored_images cascade")
    yield conn


@pytest.fixture
def source_id(db: Connection) -> UUID:
    row = db.execute(
        "insert into sources (kind, name, domain) values ('shopify', 'Example Goods', 'shop.example.com') returning id"
    ).fetchone()
    assert row is not None
    source: UUID = row[0]
    return source


@pytest.fixture
def store() -> FakeStore:
    return FakeStore()


@pytest.fixture
def shop() -> Shop:
    return Shop()


def product(external_id: str, urls: list[str], **changes: Any) -> FeedProduct:
    fields: dict[str, Any] = {
        "external_id": external_id,
        "handle": f"product-{external_id}",
        "title": f"Product {external_id}",
        "brand": "Example Goods",
        "url": f"https://shop.example.com/products/product-{external_id}",
        "price_cents": 5000,
        "currency": "USD",
        "department": [],
        "available": True,
        "images": [FeedImage(url=url) for url in urls],
        "description": "",
        "product_type": "Shirts",
    }
    return FeedProduct(**{**fields, **changes})


def stored(db: Connection, external_id: str) -> dict[str, Any]:
    with db.cursor(row_factory=dict_row) as cur:
        row = cur.execute("select * from products where external_id = %s", (external_id,)).fetchone()
    assert row is not None
    return row


def extras(db: Connection, external_id: str) -> list[tuple[int, str, int, int]]:
    rows = db.execute(
        """
        select position, i.key, i.w, i.h from product_images i join products p on p.id = i.product_id
        where p.external_id = %s order by position
        """,
        (external_id,),
    ).fetchall()
    return [(row[0], row[1], row[2], row[3]) for row in rows]


Copy = Callable[..., images.CopyReport]


@pytest.fixture
def copy(db: Connection, store: FakeStore, shop: Shop) -> Copy:
    def run(cursor: images.CopyCursor | None = None, limit: int = images.BATCH_SIZE) -> images.CopyReport:
        return images.copy_batch(db, store, cursor, limit, transport=shop.transport())

    return run


def test_copies_main_photo_at_four_widths_and_extras_at_two(
    db: Connection, source_id: UUID, store: FakeStore, shop: Shop, copy: Copy
) -> None:
    main, extra = photo(2000, 3000), photo(1600, 1200, (10, 120, 30))
    shop.files = {"https://cdn.example.com/a.jpg": main, "https://cdn.example.com/b.jpg": extra}
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg", "https://cdn.example.com/b.jpg"])])

    report = copy()

    assert (report.copied, report.failed, report.deferred, report.next) == (1, 0, 0, None)
    row = stored(db, "1")
    assert (row["image_key"], row["image_w"], row["image_h"]) == (key_of(main), 2000, 3000)
    assert row["blurhash"] and len(row["blurhash"]) == 4 + 2 * 4 * 3
    assert row["images_source"] == row["source_images"]
    assert {width: webp_size(store.objects[f"{key_of(main)}/{width}.webp"]) for width in images.MAIN_WIDTHS} == {
        360: (360, 540),
        540: (540, 810),
        1080: (1080, 1620),
        1440: (1440, 2160),
    }
    assert {width: webp_size(store.objects[f"{key_of(extra)}/{width}.webp"]) for width in images.EXTRA_WIDTHS} == {
        540: (540, 405),
        1440: (1440, 1080),
    }
    assert extras(db, "1") == [(1, key_of(extra), 1600, 1200)]
    assert len(store.objects) == 6


def test_keeps_at_most_three_extra_photos(
    db: Connection, source_id: UUID, store: FakeStore, shop: Shop, copy: Copy
) -> None:
    urls = [f"https://cdn.example.com/{n}.jpg" for n in range(6)]
    shop.files = {url: photo(600, 600, (n * 40, 0, 0)) for n, url in enumerate(urls)}
    write_feed(db, source_id, [product("1", urls)])

    copy()

    assert [position for position, *_ in extras(db, "1")] == [1, 2, 3]
    assert stored(db, "1")["image_key"] not in {key for _, key, *_ in extras(db, "1")}
    assert len(shop.requests) == 4


def test_never_enlarges_a_narrow_photo(
    db: Connection, source_id: UUID, store: FakeStore, shop: Shop, copy: Copy
) -> None:
    main = photo(500, 700)
    shop.files = {"https://cdn.example.com/a.jpg": main}
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg"])])

    copy()

    assert {width: webp_size(store.objects[f"{key_of(main)}/{width}.webp"]) for width in images.MAIN_WIDTHS} == {
        360: (360, 504),
        540: (500, 700),
        1080: (500, 700),
        1440: (500, 700),
    }


def test_applies_exif_orientation(db: Connection, source_id: UUID, shop: Shop, copy: Copy) -> None:
    shop.files = {"https://cdn.example.com/a.jpg": photo(800, 600, orientation=6)}
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg"])])

    copy()

    row = stored(db, "1")
    assert (row["image_w"], row["image_h"]) == (600, 800)


def test_keeps_transparency(db: Connection, source_id: UUID, store: FakeStore, shop: Shop, copy: Copy) -> None:
    out = BytesIO()
    Image.new("RGBA", (400, 400), (0, 0, 0, 0)).save(out, "PNG")
    shop.files = {"https://cdn.example.com/a.png": out.getvalue()}
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.png"])])

    copy()

    with Image.open(BytesIO(store.objects[f"{key_of(out.getvalue())}/360.webp"])) as webp:
        assert webp.mode == "RGBA"


def test_unchanged_products_are_not_copied_again(
    db: Connection, source_id: UUID, store: FakeStore, shop: Shop, copy: Copy
) -> None:
    shop.files = {"https://cdn.example.com/a.jpg": photo(800, 1000)}
    feed = [product("1", ["https://cdn.example.com/a.jpg"])]
    write_feed(db, source_id, feed)
    copy()
    shop.requests.clear()
    store.puts.clear()

    write_feed(db, source_id, feed)
    report = copy()

    assert (report.copied, shop.requests, store.puts) == (0, [], [])


def test_a_changed_shop_photo_gets_new_keys_and_keeps_the_old_ones(
    db: Connection, source_id: UUID, store: FakeStore, shop: Shop, copy: Copy
) -> None:
    old, new = photo(800, 1000), photo(800, 1000, (0, 0, 255))
    shop.files = {"https://cdn.example.com/a.jpg?v=1": old, "https://cdn.example.com/a.jpg?v=2": new}
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg?v=1"])])
    copy()

    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg?v=2"])])
    report = copy()

    assert report.copied == 1
    assert stored(db, "1")["image_key"] == key_of(new)
    assert all(
        f"{key}/{width}.webp" in store.objects for key in (key_of(old), key_of(new)) for width in images.MAIN_WIDTHS
    )
    assert {row[0] for row in db.execute("select key from stored_images").fetchall()} == {key_of(old), key_of(new)}


def test_the_same_bytes_at_a_new_url_are_not_encoded_again(
    db: Connection, source_id: UUID, store: FakeStore, shop: Shop, copy: Copy
) -> None:
    body = photo(800, 1000)
    shop.files = {"https://cdn.example.com/a.jpg": body, "https://cdn.example.com/a-renamed.jpg": body}
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg"])])
    copy()
    store.puts.clear()

    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a-renamed.jpg"])])
    report = copy()

    assert (report.copied, store.puts) == (1, [])
    assert stored(db, "1")["image_key"] == key_of(body)


def test_an_extra_photo_reused_as_a_main_photo_gets_only_the_missing_widths(
    db: Connection, source_id: UUID, store: FakeStore, shop: Shop, copy: Copy
) -> None:
    first, second = photo(800, 1000), photo(900, 900, (0, 90, 0))
    shop.files = {"https://cdn.example.com/1.jpg": first, "https://cdn.example.com/2.jpg": second}
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/1.jpg", "https://cdn.example.com/2.jpg"])])
    copy()
    store.puts.clear()

    write_feed(db, source_id, [product("1", ["https://cdn.example.com/2.jpg"])])
    copy()

    assert set(store.puts) == {f"{key_of(second)}/360.webp", f"{key_of(second)}/1080.webp"}
    assert extras(db, "1") == []


def test_a_broken_main_photo_fails_once_and_keeps_the_previous_image(
    db: Connection, source_id: UUID, shop: Shop, copy: Copy
) -> None:
    good = photo(800, 1000)
    shop.files = {"https://cdn.example.com/a.jpg": good, "https://cdn.example.com/gone.jpg": 404}
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg"])])
    copy()

    write_feed(db, source_id, [product("1", ["https://cdn.example.com/gone.jpg"])])
    report = copy()
    retried = copy()

    assert (report.copied, report.failed, retried.failed) == (0, 1, 0)
    row = stored(db, "1")
    assert (row["image_key"], row["image_w"], row["image_h"]) == (key_of(good), 800, 1000)
    assert row["images_source"] == row["source_images"]


def test_bytes_that_are_not_an_image_fail(db: Connection, source_id: UUID, shop: Shop, copy: Copy) -> None:
    shop.files = {"https://cdn.example.com/a.jpg": b"<html>not an image</html>"}
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg"])])

    report = copy()

    assert report.failed == 1
    assert stored(db, "1")["image_key"] is None


@pytest.mark.parametrize("status", [429, 503])
def test_a_shop_that_is_down_defers_the_product_to_the_next_run(
    db: Connection, source_id: UUID, shop: Shop, copy: Copy, status: int
) -> None:
    shop.files = {"https://cdn.example.com/a.jpg": status}
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg"])])

    deferred = copy()
    shop.files = {"https://cdn.example.com/a.jpg": photo(800, 1000)}
    retried = copy()

    assert (deferred.deferred, deferred.copied, retried.copied) == (1, 0, 1)


def test_unlisted_products_are_skipped(db: Connection, source_id: UUID, shop: Shop, copy: Copy) -> None:
    shop.files = {"http://cdn.example.com/a.jpg": photo(800, 1000)}
    write_feed(db, source_id, [product("1", ["http://cdn.example.com/a.jpg"])])

    report = copy()

    assert (report.copied, report.failed, shop.requests) == (0, 0, [])


def test_batches_continue_after_the_last_product(db: Connection, source_id: UUID, shop: Shop, copy: Copy) -> None:
    shop.files = {f"https://cdn.example.com/{n}.jpg": photo(400, 500, (n * 50, 0, 0)) for n in range(3)}
    write_feed(db, source_id, [product(str(n), [f"https://cdn.example.com/{n}.jpg"]) for n in range(3)])
    newest = max(range(3), key=lambda n: stored(db, str(n))["id"])
    shop.files[f"https://cdn.example.com/{newest}.jpg"] = 503

    first = copy(limit=2)
    second = copy(cursor=first.next, limit=2)

    assert (first.deferred, first.copied, first.next is not None) == (1, 1, True)
    assert (second.copied, second.next) == (1, None)


def test_products_without_an_image_go_first_newest_first(
    db: Connection, source_id: UUID, shop: Shop, copy: Copy
) -> None:
    shop.files = {f"https://cdn.example.com/{name}.jpg": photo(400, 500) for name in ("old", "old2", "a", "b")}
    write_feed(db, source_id, [product("old", ["https://cdn.example.com/old.jpg"])])
    copy()
    feed = [product("old", ["https://cdn.example.com/old2.jpg"])]
    for name in ("a", "b"):
        feed.append(product(name, [f"https://cdn.example.com/{name}.jpg"]))
        write_feed(db, source_id, feed)

    order: list[str] = []
    cursor: images.CopyCursor | None = None
    for _ in range(3):
        shop.requests.clear()
        report = copy(cursor=cursor, limit=1)
        order.extend(url.rsplit("/", 1)[1].removesuffix(".jpg") for url in shop.requests)
        cursor = report.next

    assert order == ["b", "a", "old2"]


def stores(db: Connection, count: int) -> list[UUID]:
    ids: list[UUID] = []
    for n in range(count):
        row = db.execute(
            "insert into sources (kind, name, domain) values ('shopify', %s, %s) returning id",
            (f"Store {n}", f"store{n}.example.com"),
        ).fetchone()
        assert row is not None
        ids.append(row[0])
    return ids


class Tracker:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.in_flight: Counter[str] = Counter()
        self.peak: Counter[str] = Counter()

    @contextmanager
    def track(self, *names: str) -> Iterator[None]:
        with self.lock:
            for name in names:
                self.in_flight[name] += 1
                self.peak[name] = max(self.peak[name], self.in_flight[name])
        try:
            yield
        finally:
            with self.lock:
                for name in names:
                    self.in_flight[name] -= 1


def write_stores(db: Connection, store_count: int, per_store: int) -> None:
    for n, sid in enumerate(stores(db, store_count)):
        write_feed(
            db,
            sid,
            [product(f"{n}-{m}", [f"https://cdn{n}.example.com/{m}.jpg"]) for m in range(per_store)],
        )


def test_copies_several_stores_at_once_and_at_most_two_products_of_one_store(db: Connection, store: FakeStore) -> None:
    body = photo(400, 500)
    tracker = Tracker()

    def handle(request: httpx.Request) -> httpx.Response:
        with tracker.track("all", request.url.host):
            time.sleep(0.05)
        return httpx.Response(200, content=body, headers={"Content-Type": "image/jpeg"})

    write_stores(db, 4, 4)

    report = images.copy_batch(db, store, transport=httpx.MockTransport(handle))

    per_store = max(count for host, count in tracker.peak.items() if host != "all")
    assert (report.copied, tracker.peak["all"], per_store) == (16, images.CONCURRENCY, images.PER_STORE_CONCURRENCY)


def test_decodes_at_most_two_photos_at_once(
    db: Connection, store: FakeStore, shop: Shop, monkeypatch: pytest.MonkeyPatch
) -> None:
    tracker = Tracker()
    decode = images.decode

    def slow_decode(data: bytes) -> Image.Image:
        with tracker.track("decode"):
            time.sleep(0.05)
            return decode(data)

    monkeypatch.setattr(images, "decode", slow_decode)
    shop.files = {f"https://cdn{n}.example.com/{m}.jpg": photo(400, 500) for n in range(4) for m in range(4)}
    write_stores(db, 4, 4)

    report = images.copy_batch(db, store, transport=shop.transport())

    assert (report.copied, tracker.peak["decode"]) == (16, images.DECODE_CONCURRENCY)


def test_picks_walk_the_primary_key_backwards_without_sorting(db: Connection, source_id: UUID) -> None:
    db.execute(
        """
        insert into products (source_id, external_id, title, store_name, url, currency, source_images, image_key)
        select %s, n::text, 'Product', 'Example Goods', 'https://shop.example.com', 'USD', '[]'::jsonb,
          case when n %% 2 = 0 then 'p/x' end
        from generate_series(1, 20000) n
        """,
        (source_id,),
    )
    db.execute("analyze products")

    plans = [
        "\n".join(
            row[0]
            for row in db.execute(
                "explain " + images._PICK, {"has_image": has_image, "before": images._TOP, "limit": images.BATCH_SIZE}
            ).fetchall()
        )
        for has_image in (False, True)
    ]

    assert all("Index Scan Backward using products_pkey" in plan and "Sort" not in plan for plan in plans), plans


def test_a_product_imported_during_a_run_starts_one_new_run(
    db: Connection, source_id: UUID, shop: Shop, copy: Copy
) -> None:
    shop.files = {"https://cdn.example.com/a.jpg": photo(400, 500), "https://cdn.example.com/b.jpg": 503}
    write_feed(db, source_id, [product("a", ["https://cdn.example.com/a.jpg"])])

    reports = [copy(limit=1)]
    write_feed(
        db,
        source_id,
        [product("a", ["https://cdn.example.com/a.jpg"]), product("b", ["https://cdn.example.com/b.jpg"])],
    )
    while reports[-1].next is not None and len(reports) < 10:
        reports.append(copy(cursor=reports[-1].next, limit=1))

    restarted = [report.next for report in reports if report.next is not None and report.next.before is None]
    assert [(r.copied, r.deferred) for r in reports] == [(1, 0), (0, 0), (0, 1), (0, 0)]
    assert len(restarted) == 1
    assert reports[-1].next is None


def test_an_unexpected_error_stops_starting_products_and_raises(db: Connection, shop: Shop) -> None:
    class BrokenStore(FakeStore):
        def put(self, key: str, body: bytes) -> None:
            raise RuntimeError("bucket is down")

    shop.files = {f"https://cdn{n}.example.com/{m}.jpg": photo(400, 500) for n in range(4) for m in range(8)}
    write_stores(db, 4, 8)

    with pytest.raises(RuntimeError, match="bucket is down"):
        images.copy_batch(db, BrokenStore(), transport=shop.transport())

    assert len(shop.requests) < 32
    assert db.execute("select count(*) from products where images_source is not null").fetchone() == (0,)


def test_nothing_is_written_when_the_import_changed_the_photos_meanwhile(
    db: Connection, source_id: UUID, store: FakeStore, shop: Shop
) -> None:
    shop.files = {"https://cdn.example.com/a.jpg": photo(800, 1000)}
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg"])])
    row = stored(db, "1")
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/b.jpg"])])

    with images.client(shop.transport()) as http:
        images.copy_product(db, http, store, row["id"], row["source_images"])

    after = stored(db, "1")
    assert (after["image_key"], after["images_source"]) == (None, None)


def test_prune_deletes_only_images_unused_for_90_days(
    db: Connection, source_id: UUID, store: FakeStore, shop: Shop, copy: Copy
) -> None:
    in_use, replaced_long_ago, replaced_recently = (
        photo(800, 1000),
        photo(800, 1000, (1, 2, 3)),
        photo(800, 1000, (4, 5, 6)),
    )
    shop.files = {
        "https://cdn.example.com/a.jpg": replaced_long_ago,
        "https://cdn.example.com/b.jpg": replaced_recently,
        "https://cdn.example.com/c.jpg": in_use,
    }
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg"])])
    copy()
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/b.jpg"])])
    copy()
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/c.jpg"])])
    copy()
    db.execute("update stored_images set last_used_at = now() - interval '91 days'")
    db.execute(
        "update stored_images set last_used_at = now() - interval '89 days' where key = %s",
        (key_of(replaced_recently),),
    )

    deleted = images.prune(db, store)

    assert deleted == 1
    assert {key.rsplit("/", 1)[0] for key in store.objects} == {key_of(in_use), key_of(replaced_recently)}
    assert {row[0] for row in db.execute("select key from stored_images").fetchall()} == {
        key_of(in_use),
        key_of(replaced_recently),
    }


def test_key_pattern_accepts_only_sized_image_keys() -> None:
    digest = "a" * 64
    assert images.KEY_PATTERN.fullmatch(f"p/{digest}/1440.webp")
    for bad in [f"p/{digest}/1441.webp", f"p/{digest}", f"p/{'A' * 64}/360.webp", f"p/../{digest}/360.webp", ""]:
        assert not images.KEY_PATTERN.fullmatch(bad)


@pytest.mark.parametrize(
    "error",
    [
        httpx.DecodingError("bad gzip"),
        httpx.TooManyRedirects("loop"),
        httpx.UnsupportedProtocol("nope"),
        httpx.RemoteProtocolError("garbled"),
    ],
)
def test_a_download_error_retrying_wont_fix_skips_the_product_and_the_batch_continues(
    db: Connection, source_id: UUID, shop: Shop, copy: Copy, error: Exception
) -> None:
    shop.files = {"https://cdn.example.com/0.jpg": error, "https://cdn.example.com/1.jpg": photo(400, 500)}
    write_feed(db, source_id, [product(str(n), [f"https://cdn.example.com/{n}.jpg"]) for n in range(2)])

    report = copy()

    assert (report.failed, report.copied) == (1, 1)
    assert stored(db, "0")["images_source"] is not None


def test_an_invalid_url_skips_the_product(db: Connection, source_id: UUID, shop: Shop, copy: Copy) -> None:
    shop.files = {"https://cdn.example.com/1.jpg": photo(400, 500)}
    write_feed(
        db,
        source_id,
        [product("0", ["https://[::1/0.jpg"]), product("1", ["https://cdn.example.com/1.jpg"])],
    )

    report = copy()

    assert (report.failed, report.copied) == (1, 1)


@pytest.mark.parametrize(
    "target",
    [
        "http://pipeline-worker.railway.internal:8080/health",
        "https://pipeline-worker.railway.internal/health",
        "https://postgres.railway.internal./",
        "http://cdn.example.com/a.jpg",
        "https://private.example.com/a.jpg",
        "https://loopback.example.com/a.jpg",
        "https://metadata.example.com/latest/meta-data/",
        "https://mixed.example.com/a.jpg",
        "https://mapped.example.com/a.jpg",
        "https://10.0.0.5/a.jpg",
        "https://[::1]/a.jpg",
        "https://localhost/a.jpg",
    ],
)
def test_redirects_to_internal_or_insecure_urls_are_never_requested(
    db: Connection, source_id: UUID, shop: Shop, copy: Copy, target: str
) -> None:
    shop.files = {"https://cdn.example.com/a.jpg": Redirect(target), target: photo(400, 500)}
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg"])])

    report = copy()

    assert report.failed == 1
    assert shop.requests == ["https://cdn.example.com/a.jpg"]


def test_a_main_url_on_a_private_address_is_never_requested(
    db: Connection, source_id: UUID, shop: Shop, copy: Copy
) -> None:
    write_feed(db, source_id, [product("1", ["https://private.example.com/a.jpg"])])

    report = copy()

    assert (report.failed, shop.requests) == (1, [])


def test_follows_a_few_public_https_redirects(db: Connection, source_id: UUID, shop: Shop, copy: Copy) -> None:
    body = photo(400, 500)
    shop.files = {
        "https://cdn.example.com/a.jpg": Redirect("https://cdn2.example.com/a.jpg"),
        "https://cdn2.example.com/a.jpg": Redirect("/final.jpg"),
        "https://cdn2.example.com/final.jpg": body,
    }
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg"])])

    copy()

    assert stored(db, "1")["image_key"] == key_of(body)


def test_too_many_redirects_fail_the_product(db: Connection, source_id: UUID, shop: Shop, copy: Copy) -> None:
    shop.files = {
        f"https://cdn.example.com/{n}.jpg": Redirect(f"https://cdn.example.com/{n + 1}.jpg") for n in range(10)
    }
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/0.jpg"])])

    report = copy()

    assert report.failed == 1
    assert len(shop.requests) == store_client.MAX_REDIRECTS + 1


def test_prune_keeps_the_photos_of_hidden_products(
    db: Connection, source_id: UUID, store: FakeStore, shop: Shop, copy: Copy
) -> None:
    shop.files = {"https://cdn.example.com/a.jpg": photo(800, 1000)}
    write_feed(db, source_id, [product("1", ["https://cdn.example.com/a.jpg"])])
    copy()
    db.execute("update products set listed = false")
    db.execute("update stored_images set last_used_at = now() - interval '91 days'")

    assert images.prune(db, store) == 0
    assert len(store.objects) == len(images.MAIN_WIDTHS)
