import gzip
import json
from collections.abc import Callable, Iterator
from typing import Any
from uuid import UUID

import psycopg
import pytest
from psycopg import Connection

from tag_pipeline import catalog_copy, catalog_load, handlers
from tag_pipeline.catalog_copy import COPIED
from tag_pipeline.handlers import HANDLERS
from tag_pipeline.jobs import enqueue
from tag_pipeline.worker import run_once

CLEAR = """truncate sources, labels, "user", label_batches, jobs cascade"""
STORE = "01900000-0000-7000-8000-000000000001"
MINIMAL = "01900000-0000-7000-8000-000000000011"
COASTAL = "01900000-0000-7000-8000-000000000012"
OLD = "01900000-0000-7000-8000-000000000013"


def product(n: int) -> UUID:
    return UUID(f"01900000-0000-7000-8000-00000000010{n}")


SHIRT, SHOES, BAG = product(1), product(2), product(3)


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    conn.execute(CLEAR)
    yield conn
    conn.execute(CLEAR)


@pytest.fixture
def copy(db: Connection) -> bytes:
    db.execute(
        f"""
        insert into sources (id, kind, name, domain) values ('{STORE}', 'shopify', 'Shop', 'shop.example.com');
        insert into labels (id, slug, name, kind, status, merged_into) values
          ('{OLD}', 'old', 'Old', 'style', 'merged', '{MINIMAL}'),
          ('{MINIMAL}', 'minimal', 'Minimal', 'style', 'visible', null),
          ('{COASTAL}', 'coastal', 'Coastal', 'style', 'visible', null);
        insert into onboarding_labels (position, label_id) values (1, '{MINIMAL}');
        insert into products (id, source_id, external_id, handle, title, store_name, url, price_cents, currency,
          image_key, label_ids, colors, department, description)
        select ('01900000-0000-7000-8000-00000000010' || n)::uuid, '{STORE}', n::text, 'p' || n, 'Linen "shirt" ' || n,
          'Shop', 'https://shop.example.com/products/p' || n, 1000, 'USD', 'p/' || n, array['{MINIMAL}'::uuid],
          '{{black}}', '{{women,men}}', 'left out'
        from generate_series(1, 3) n;
        insert into product_images (product_id, position, key, w, h)
        select id, n, 'p/x', 100, 150 from products, generate_series(1, 2) n;
        insert into product_labels (product_id, label_id, weight, label_version)
        select id, '{MINIMAL}', 0.7, 1 from products;
        """
    )
    body = catalog_copy.build(db).body
    db.execute(CLEAR)
    return body


def edited(body: bytes, edit: Callable[[dict[str, Any], dict[str, list[dict[str, Any]]]], None]) -> bytes:
    manifest, *lines = [json.loads(line) for line in gzip.decompress(body).splitlines()]
    tables = {line["table"]: line["rows"] for line in lines}
    edit(manifest, tables)
    out = [manifest, *({"table": table, "rows": rows} for table, rows in tables.items())]
    return gzip.compress("\n".join(json.dumps(line) for line in out).encode())


def without(gone: UUID) -> Callable[[dict[str, Any], dict[str, list[dict[str, Any]]]], None]:
    def edit(manifest: dict[str, Any], tables: dict[str, list[dict[str, Any]]]) -> None:
        for table, key in (("products", "id"), ("product_images", "product_id"), ("product_labels", "product_id")):
            tables[table] = [row for row in tables[table] if row[key] != str(gone)]

    return edit


def rows(db: Connection, query: str) -> list[tuple[Any, ...]]:
    return db.execute(query.encode()).fetchall()


def test_a_loaded_copy_makes_the_same_copy_again(db: Connection, copy: bytes) -> None:
    assert catalog_load.load(db, copy) == 3

    first, second = (gzip.decompress(body).splitlines()[1:] for body in (copy, catalog_copy.build(db).body))
    assert first == second
    assert rows(db, "select description, search is not null, search_text from products where external_id = '1'") == [
        ("", True, 'Linen "shirt" 1 Shop Minimal')
    ]


def test_loading_again_rewrites_nothing(db: Connection, copy: bytes) -> None:
    catalog_load.load(db, copy)
    versions = """
        select id::text, xmin::text from products
        union all select product_id::text || position, xmin::text from product_images order by 1
    """
    before = rows(db, versions)

    catalog_load.load(db, copy)

    assert rows(db, versions) == before


def test_a_refresh_updates_products_and_keeps_testers_tags_and_boards(
    db: Connection, copy: bytes, tag_product: Callable[[UUID], None]
) -> None:
    catalog_load.load(db, copy)
    tag_product(SHIRT)
    db.execute("insert into boards (owner_id, name, position) select user_id, 'Mine', 'a0' from tags")
    db.execute("insert into board_items (board_id, tag_id, position) select b.id, t.id, 'a0' from boards b, tags t")
    people = [rows(db, f"select * from {table}") for table in ('"user"', "tags", "boards", "board_items")]

    def edit(manifest: dict[str, Any], tables: dict[str, list[dict[str, Any]]]) -> None:
        shirt = next(row for row in tables["products"] if row["id"] == str(SHIRT))
        shirt |= {"price_cents": 900, "label_ids": [COASTAL], "title": "Silk shirt"}
        tables["product_images"] = [row for row in tables["product_images"] if row["position"] == 1]
        for row in tables["product_labels"]:
            row["label_id"] = COASTAL

    catalog_load.load(db, edited(copy, edit))

    assert rows(db, f"select price_cents, title, search_text from products where id = '{SHIRT}'") == [
        (900, "Silk shirt", "Silk shirt Shop Coastal")
    ]
    assert rows(db, "select distinct position from product_images") == [(1,)]
    assert rows(db, "select distinct label_id::text from product_labels") == [(COASTAL,)]
    assert [rows(db, f"select * from {table}") for table in ('"user"', "tags", "boards", "board_items")] == people


def test_a_product_gone_from_production_stays_only_when_tagged(
    db: Connection, copy: bytes, tag_product: Callable[[UUID], None]
) -> None:
    catalog_load.load(db, copy)
    tag_product(SHIRT)

    assert catalog_load.load(db, edited(edited(copy, without(SHIRT)), without(SHOES))) == 1

    assert rows(db, "select id, listed from products order by id") == [(SHIRT, False), (BAG, True)]
    assert rows(db, "select product_id from tags") == [(SHIRT,)]


def test_a_product_production_recreated_under_a_new_id_loads(
    db: Connection, copy: bytes, tag_product: Callable[[UUID], None]
) -> None:
    catalog_load.load(db, copy)
    tag_product(SHIRT)
    new = product(9)
    renamed = gzip.compress(gzip.decompress(copy).replace(str(SHIRT).encode(), str(new).encode()))

    catalog_load.load(db, renamed)

    assert rows(db, "select id, external_id, listed from products order by id") == [
        (SHIRT, f"replaced-{SHIRT}", False),
        (SHOES, "2", True),
        (BAG, "3", True),
        (new, "1", True),
    ]


def test_labels_a_pull_request_changed_are_kept(db: Connection, copy: bytes) -> None:
    db.execute(
        f"""insert into labels (id, slug, name, kind, status)
            values ('{MINIMAL}', 'minimal', 'Pared back', 'style', 'visible')"""
    )

    catalog_load.load(db, copy)

    assert rows(db, "select name, merged_into::text from labels order by name") == [
        ("Coastal", None),
        ("Old", MINIMAL),
        ("Pared back", None),
    ]


def test_columns_on_only_one_side_are_skipped(db: Connection, copy: bytes) -> None:
    def edit(manifest: dict[str, Any], tables: dict[str, list[dict[str, Any]]]) -> None:
        manifest["tables"]["products"].append("from_a_newer_production")
        manifest["tables"]["products"].remove("colors")
        for row in tables["products"]:
            row["from_a_newer_production"] = 1
            del row["colors"]

    db.execute("alter table products add column only_in_this_pr text not null default 'x'")
    try:
        assert catalog_load.load(db, edited(copy, edit)) == 3
        assert rows(db, "select distinct only_in_this_pr, colors from products") == [("x", [])]
    finally:
        db.execute("alter table products drop column only_in_this_pr")


def test_a_database_with_import_history_is_refused(db: Connection, copy: bytes) -> None:
    db.execute(
        f"insert into sources (id, kind, name, domain) values ('{STORE}', 'shopify', 'Real', 'real.example.com')"
    )
    db.execute(
        """insert into import_runs (source_id, started_at, seen, dropped, inserted, changed, invalid, unavailable)
           select id, now(), 1, 1, 1, 1, 1, 1 from sources"""
    )

    with pytest.raises(psycopg.errors.RaiseException, match="import history"):
        catalog_load.load(db, copy)

    assert rows(db, "select name from sources") == [("Real",)]


@pytest.mark.parametrize("broken", ["empty", "format"])
def test_a_bad_copy_changes_nothing(db: Connection, copy: bytes, broken: str) -> None:
    def edit(manifest: dict[str, Any], tables: dict[str, list[dict[str, Any]]]) -> None:
        if broken == "format":
            manifest["format"] = 2
        else:
            tables["products"] = []

    catalog_load.load(db, copy)

    with pytest.raises(psycopg.errors.RaiseException):
        catalog_load.load(db, edited(copy, edit))

    assert rows(db, "select count(*) from products where listed") == [(3,)]


def test_the_sql_loads_exactly_the_tables_that_are_copied() -> None:
    listed = catalog_load.LOAD_SQL.decode().split("array[", 1)[1].split("]", 1)[0]
    assert [name.strip(" '") for name in listed.split(",")] == list(COPIED)


READ_ENV = {f"CATALOG_COPY_READ_{name}": "x" for name in ("BUCKET", "REGION", "ACCESS_KEY_ID", "SECRET_ACCESS_KEY")}


@pytest.mark.parametrize(
    ("current", "production", "credentials", "saved", "loaded"),
    [
        ("test", "prod", True, True, 3),
        ("test", "prod", True, False, 0),
        ("test", "prod", False, True, 0),
        ("prod", "prod", True, True, 0),
        ("test", "", True, True, 0),
        ("", "prod", True, True, 0),
    ],
)
def test_the_daily_job_loads_only_in_a_known_test_environment(
    db: Connection,
    lock_conn: Connection,
    copy: bytes,
    monkeypatch: pytest.MonkeyPatch,
    current: str,
    production: str,
    credentials: bool,
    saved: bool,
    loaded: int,
) -> None:
    class Bucket:
        def get(self, key: str) -> bytes | None:
            assert key == "latest.json.gz"
            return copy if saved else None

    monkeypatch.setenv("RAILWAY_ENVIRONMENT_ID", current)
    monkeypatch.setenv("PRODUCTION_ENVIRONMENT_ID", production)
    if credentials:
        for name, value in {**READ_ENV, "CATALOG_COPY_READ_ENDPOINT": "https://storage.example.com"}.items():
            monkeypatch.setenv(name, value)
    monkeypatch.setattr(handlers, "S3Store", lambda settings: Bucket())
    enqueue(db, catalog_load.JOB_KIND)

    assert run_once(db, lock_conn, HANDLERS)

    assert rows(db, "select status from jobs") == [("done",)]
    assert rows(db, "select count(*) from products") == [(loaded,)]
