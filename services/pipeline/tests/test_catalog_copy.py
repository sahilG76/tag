import gzip
import json
from collections.abc import Iterator
from datetime import UTC, datetime, timedelta
from typing import Any
from uuid import UUID

import pytest
from psycopg import Connection, sql
from pydantic import JsonValue

from tag_pipeline import catalog_copy, handlers
from tag_pipeline.catalog_copy import COPIED, EmptyCatalogError, PersonalDataError
from tag_pipeline.handlers import HANDLERS
from tag_pipeline.jobs import enqueue
from tag_pipeline.worker import run_once

PRODUCT_TABLES = ["sources", "labels", "products", "product_images", "product_labels", "onboarding_labels"]
AVA = UUID("01900000-0000-7000-8000-00000000aaaa")
BEN = UUID("01900000-0000-7000-8000-00000000bbbb")
SECRET = "do-not-copy"

BUCKET_ENV = {
    "CATALOG_COPY_BUCKET": "catalog-copy-abc123",
    "CATALOG_COPY_ENDPOINT": "https://storage.example.com",
    "CATALOG_COPY_REGION": "auto",
    "CATALOG_COPY_ACCESS_KEY_ID": "id",
    "CATALOG_COPY_SECRET_ACCESS_KEY": "secret",
}


class FakeBucket:
    def __init__(self) -> None:
        self.files: dict[str, bytes] = {}
        self.fail = False

    def put(self, key: str, body: bytes, content_type: str, cache_control: str) -> None:
        if self.fail:
            raise RuntimeError("the bucket is down")
        assert (content_type, cache_control) == ("application/gzip", "no-store")
        self.files[key] = body

    def get(self, key: str) -> bytes | None:
        return self.files.get(key)


@pytest.fixture
def bucket(monkeypatch: pytest.MonkeyPatch) -> FakeBucket:
    fake = FakeBucket()
    for name, value in BUCKET_ENV.items():
        monkeypatch.setenv(name, value)
    monkeypatch.setattr(handlers, "S3Store", lambda settings: fake)
    return fake


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    def clear() -> None:
        conn.execute(
            """truncate sources, labels, "user", verification, search_queries, stored_images, label_batches,
               label_candidates, jobs cascade"""
        )

    clear()
    conn.execute(
        """
        with source as (
          insert into sources (kind, name, domain, feed_url, permission_note)
          values ('shopify', 'Shop', 'shop.example.com', 'https://do-not-copy.example.com', 'do-not-copy') returning id
        ), survivor as (
          insert into labels (slug, name, kind, status) values ('minimal', 'Minimal', 'style', 'visible') returning id
        ), product as (
          insert into products (source_id, external_id, handle, title, store_name, url, price_cents, currency,
            image_key, label_ids, colors, description, retailer_tags)
          select source.id, n::text, 'shirt-' || n, E'Shirt "é"\\n' || n, 'Shop',
            'https://shop.example.com/products/' || n, 1000 + n, 'USD', 'p/' || n, array[survivor.id],
            '{black,red}', 'do-not-copy', '{do-not-copy}'
          from source, survivor, generate_series(1, 2500) n
          returning id, label_ids
        ), image as (
          insert into product_images (product_id, position, key, w, h) select id, 1, 'p/extra', 100, 150 from product
        ), onboarding as (
          insert into onboarding_labels (position, label_id) select 1, id from survivor
        )
        insert into product_labels (product_id, label_id, weight, label_version)
        select id, label_ids[1], 0.7, 1 from product
        """
    )
    yield conn
    clear()


def add_people(db: Connection) -> None:
    row = db.execute("select id, label_ids[1] from products limit 1").fetchone()
    assert row is not None
    ids = {"ava": AVA, "ben": BEN, "product": row[0], "label": row[1], "secret": SECRET}
    for statement in (
        """insert into "user" (id, name, email, "emailVerified") values
             (%(ava)s, 'do-not-copy', 'do-not-copy@example.com', true),
             (%(ben)s, 'do-not-copy', 'b-do-not-copy', true)""",
        """insert into session ("expiresAt", token, "updatedAt", "ipAddress", "userId")
             values (now(), 'do-not-copy', now(), 'do-not-copy', %(ava)s)""",
        """insert into account ("accountId", "providerId", "userId", "updatedAt")
             values ('do-not-copy', 'do-not-copy', %(ava)s, now())""",
        """insert into verification (identifier, value, "expiresAt") values ('do-not-copy', 'do-not-copy', now())""",
        """insert into profiles (user_id, username, name, pronouns)
             values (%(ava)s, 'ava', 'do-not-copy', 'do-not-copy')""",
        "insert into phone_hashes (user_id, hash) values (%(ava)s, 'do-not-copy'::bytea)",
        "insert into friend_requests (from_id, to_id) values (%(ava)s, %(ben)s)",
        "insert into friendships (user_a, user_b) values (%(ava)s, %(ben)s)",
        "insert into invites (user_id, code) values (%(ava)s, 'do-not-copy')",
        "insert into push_tokens (token, user_id, env) values ('do-not-copy', %(ava)s, 'sandbox')",
        """insert into tags (user_id, product_id, source, source_ref)
             values (%(ava)s, %(product)s, 'detail', 'do-not-copy')""",
        "insert into boards (owner_id, name, position) values (%(ava)s, 'do-not-copy', 'do-not-copy')",
        "insert into board_items (board_id, tag_id, position) select b.id, t.id, 'do-not-copy' from boards b, tags t",
        "insert into taste_picks (user_id, label_id) values (%(ava)s, %(label)s)",
        "insert into user_taste (user_id, dim, dim_id, score) values (%(ava)s, 'brand', 'do-not-copy', 1)",
        "insert into impressions (user_id, product_id, surface) values (%(ava)s, %(product)s, 'do-not-copy')",
        "insert into clicks (user_id, product_id, surface) values (%(ava)s, %(product)s, 'detail')",
        "insert into feed_snapshots (user_id, product_ids) values (%(ava)s, array[%(product)s::uuid])",
        """insert into hidden_products (user_id, product_id, taste)
             values (%(ava)s, %(product)s, '[{"dim": "brand", "dim_id": "do-not-copy", "score": -1}]')""",
        "insert into search_queries (query, day) values ('do-not-copy', date_trunc('day', now(), 'UTC'))",
        "insert into jobs (kind, payload, run_after) values ('do-not-copy', '{}', 'infinity')",
        "insert into label_candidates (name) values ('do-not-copy')",
        "insert into label_suggestions (product_id, text) values (%(product)s, 'do-not-copy')",
        """insert into label_batches (provider_batch_id, label_version, items, product_count, estimated_cost_usd)
             values ('do-not-copy', 1, '[]', 1, 1)""",
        "insert into stored_images (key) values ('do-not-copy')",
        """insert into import_runs (source_id, started_at, seen, dropped, inserted, changed, invalid, unavailable)
             select id, now(), 1, 1, 1, 1, 1, 1 from sources""",
    ):
        db.execute(statement, ids)


def read(body: bytes) -> tuple[dict[str, Any], dict[str, list[dict[str, Any]]]]:
    manifest, *lines = [json.loads(line) for line in gzip.decompress(body).splitlines()]
    tables: dict[str, list[dict[str, Any]]] = {table: [] for table in manifest["tables"]}
    for line in lines:
        assert len(line["rows"]) <= catalog_copy.ROWS_PER_LINE
        tables[line["table"]] += line["rows"]
    return manifest, tables


def queue(db: Connection) -> list[tuple[str, str]]:
    return [(row[0], row[1]) for row in db.execute("select kind, status from jobs order by created_at").fetchall()]


def test_only_product_tables_are_copied() -> None:
    assert list(COPIED) == PRODUCT_TABLES


def test_no_copied_table_holds_or_leads_to_personal_data(db: Connection) -> None:
    assert catalog_copy.personal_tables(db).isdisjoint(COPIED)


def test_personal_tables_are_found_by_foreign_key_and_by_column_name(db: Connection) -> None:
    found = catalog_copy.personal_tables(db)

    assert {"user", "session", "account", "profiles", "phone_hashes", "friendships", "friend_requests"} <= found
    assert {"push_tokens", "tags", "boards", "board_items", "taste_picks", "user_taste"} <= found
    assert {"impressions", "clicks", "feed_snapshots"} <= found
    db.execute("create table visits (id int, visitor_user_id uuid)")
    try:
        assert "visits" in catalog_copy.personal_tables(db)
    finally:
        db.execute("drop table visits")


@pytest.mark.parametrize("table", ["user", "tags", "boards", "board_items", "clicks", "profiles"])
def test_a_personal_table_added_to_the_list_stops_the_copy(db: Connection, table: str) -> None:
    with pytest.raises(PersonalDataError, match=table):
        catalog_copy.build(db, {**COPIED, table: ("id",)})


def test_the_copy_holds_every_row_of_the_listed_columns_and_nothing_about_people(db: Connection) -> None:
    add_people(db)
    tables = {
        row[0]
        for row in db.execute(
            "select relname from pg_class where relnamespace = 'public'::regnamespace and relkind in ('r', 'p')"
        )
    }
    empty = {
        table
        for table in tables
        if db.execute(sql.SQL("select 1 from {} limit 1").format(sql.Identifier(table))).fetchone() is None
    }
    assert empty == set(), "fill every new table in add_people, so this test covers it"

    copy = catalog_copy.build(db)

    text = gzip.decompress(copy.body).decode()
    for secret in (SECRET, str(AVA), str(BEN)):
        assert secret not in text
    manifest, rows = read(copy.body)
    assert manifest["format"] == 1
    assert manifest["tables"] == {table: list(columns) for table, columns in COPIED.items()}
    assert copy.rows == {table: len(rows[table]) for table in COPIED}
    assert copy.rows["products"] == 2500
    for table, columns in COPIED.items():
        assert all(tuple(row) == columns for row in rows[table])
    assert rows["products"][0]["title"].startswith('Shirt "é"\n')


def test_an_empty_catalog_never_replaces_the_copy(db: Connection) -> None:
    db.execute("update products set listed = false")

    with pytest.raises(EmptyCatalogError):
        catalog_copy.build(db)


@pytest.mark.usefixtures("in_production")
def test_the_job_saves_the_copy(db: Connection, lock_conn: Connection, bucket: FakeBucket) -> None:
    enqueue(db, catalog_copy.JOB_KIND)

    assert run_once(db, lock_conn, HANDLERS)

    assert queue(db) == [("save_catalog_copy", "done")]
    assert list(bucket.files) == ["latest.json.gz"]
    assert len(read(bucket.files["latest.json.gz"])[1]["products"]) == 2500


@pytest.mark.usefixtures("in_production")
@pytest.mark.parametrize("kind", ["import_source", "apply_store_cap", "copy_images"])
def test_the_job_waits_for_imports_the_cap_and_photos(
    db: Connection, lock_conn: Connection, bucket: FakeBucket, kind: str
) -> None:
    enqueue(db, kind, run_after=datetime.now(UTC) + timedelta(minutes=5))
    enqueue(db, catalog_copy.JOB_KIND)

    assert run_once(db, lock_conn, HANDLERS)

    assert bucket.files == {}
    assert queue(db) == [(kind, "queued"), ("save_catalog_copy", "done"), ("save_catalog_copy", "queued")]
    delay = db.execute(
        "select run_after - now() from jobs where kind = 'save_catalog_copy' and status = 'queued'"
    ).fetchone()
    assert delay is not None
    assert timedelta(minutes=9) < delay[0] <= timedelta(minutes=10)


@pytest.mark.usefixtures("in_production")
def test_the_job_stops_waiting_after_six_hours(db: Connection, lock_conn: Connection, bucket: FakeBucket) -> None:
    enqueue(db, "copy_images", run_after=datetime.now(UTC) + timedelta(minutes=5))
    enqueue(db, catalog_copy.JOB_KIND, {"waiting_since": (datetime.now(UTC) - timedelta(hours=7)).isoformat()})

    assert run_once(db, lock_conn, HANDLERS)

    assert list(bucket.files) == ["latest.json.gz"]


@pytest.mark.usefixtures("in_production")
def test_a_failed_save_touches_nothing_but_its_own_job(
    db: Connection, lock_conn: Connection, bucket: FakeBucket
) -> None:
    products = db.execute("select * from products order by id").fetchall()
    imported = enqueue(db, "import_source")
    db.execute("update jobs set status = 'done' where id = %s", (imported,))
    bucket.fail = True
    enqueue(db, catalog_copy.JOB_KIND)

    assert run_once(db, lock_conn, HANDLERS)

    assert queue(db) == [("import_source", "done"), ("save_catalog_copy", "queued")]
    assert db.execute("select * from products order by id").fetchall() == products


@pytest.mark.usefixtures("in_production")
@pytest.mark.parametrize(
    ("listed", "payload", "saved"),
    [(1250, {}, True), (1249, {}, False), (1249, {"allow_shrink": True}, True), (1249, {"allow_shrink": "no"}, False)],
)
def test_a_copy_that_lost_more_than_half_the_shown_products_keeps_the_last_one(
    db: Connection,
    lock_conn: Connection,
    bucket: FakeBucket,
    listed: int,
    payload: dict[str, JsonValue],
    saved: bool,
    caplog: pytest.LogCaptureFixture,
) -> None:
    last = catalog_copy.build(db).body
    bucket.files["latest.json.gz"] = last
    db.execute("update products set listed = external_id::int <= %s", (listed,))
    enqueue(db, catalog_copy.JOB_KIND, payload)

    assert run_once(db, lock_conn, HANDLERS)

    assert queue(db) == [("save_catalog_copy", "done" if saved else "failed")]
    assert (bucket.files["latest.json.gz"] != last) == saved
    assert any(record.levelname == "ERROR" for record in caplog.records) != saved


@pytest.mark.parametrize("previous", [None, b"", b"not gzip", gzip.compress(b"{}\nnot json"), gzip.compress(b"{}\n{}")])
def test_a_missing_or_unreadable_last_copy_is_replaced(db: Connection, previous: bytes | None) -> None:
    catalog_copy.refuse_shrunk(catalog_copy.build(db), previous)


@pytest.mark.usefixtures("in_production")
def test_waiting_keeps_the_rest_of_the_payload(db: Connection, lock_conn: Connection, bucket: FakeBucket) -> None:
    enqueue(db, "copy_images", run_after=datetime.now(UTC) + timedelta(minutes=5))
    enqueue(db, catalog_copy.JOB_KIND, {"allow_shrink": True})

    assert run_once(db, lock_conn, HANDLERS)

    waiting = db.execute("select payload from jobs where kind = 'save_catalog_copy' and status = 'queued'").fetchone()
    assert waiting is not None
    assert waiting[0].keys() == {"allow_shrink", "waiting_since"}
    assert waiting[0]["allow_shrink"] is True
