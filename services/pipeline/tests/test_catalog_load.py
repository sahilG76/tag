import gzip
import json
from collections.abc import Callable, Iterator
from typing import Any
from uuid import UUID

import pytest
from psycopg import Connection

from tag_pipeline import catalog_copy, catalog_load, handlers, labels
from tag_pipeline.catalog_copy import COPIED
from tag_pipeline.catalog_load import CopyRefusedError
from tag_pipeline.handlers import HANDLERS
from tag_pipeline.jobs import enqueue
from tag_pipeline.labels import LabelIdConflict, LabelList, LabelSpec
from tag_pipeline.worker import run_once

CLEAR = """truncate sources, labels, "user", label_batches, jobs cascade"""
STORE = "01900000-0000-7000-8000-000000000001"
MINIMAL = "01900000-0000-7000-8000-000000000011"
COASTAL = "01900000-0000-7000-8000-000000000012"
OLD = "01900000-0000-7000-8000-000000000013"


def label_file(name: str = "Minimal", label_id: str = MINIMAL) -> LabelList:
    spec = LabelSpec(id=UUID(label_id), slug="minimal", name=name, definition="Plain and quiet.")
    return LabelList(styles=(spec,), categories=())


def load(db: Connection, body: bytes, label_list: LabelList | None = None) -> int:
    return catalog_load.load(db, body, label_list or label_file())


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
        insert into labels (id, slug, name, kind, definition, status, merged_into) values
          ('{OLD}', 'old', 'Old', 'style', null, 'merged', '{MINIMAL}'),
          ('{MINIMAL}', 'minimal', 'Minimal', 'style', 'Plain and quiet.', 'visible', null),
          ('{COASTAL}', 'coastal', 'Coastal', 'style', null, 'visible', null);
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
    assert load(db, copy) == 3

    first, second = (gzip.decompress(body).splitlines()[1:] for body in (copy, catalog_copy.build(db).body))
    assert first == second
    assert rows(db, "select description, search is not null, search_text from products where external_id = '1'") == [
        ("", True, 'Linen "shirt" 1 Shop Minimal')
    ]


def test_loading_again_rewrites_nothing(db: Connection, copy: bytes) -> None:
    load(db, copy)
    versions = """
        select id::text, xmin::text from products
        union all select product_id::text || position, xmin::text from product_images order by 1
    """
    before = rows(db, versions)

    load(db, copy)

    assert rows(db, versions) == before


def test_a_refresh_updates_products_and_keeps_testers_tags_and_boards(
    db: Connection, copy: bytes, tag_product: Callable[[UUID], None]
) -> None:
    load(db, copy)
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

    load(db, edited(copy, edit))

    assert rows(db, f"select price_cents, title, search_text from products where id = '{SHIRT}'") == [
        (900, "Silk shirt", "Silk shirt Shop Coastal")
    ]
    assert rows(db, "select distinct position from product_images") == [(1,)]
    assert rows(db, "select distinct label_id::text from product_labels") == [(COASTAL,)]
    assert [rows(db, f"select * from {table}") for table in ('"user"', "tags", "boards", "board_items")] == people


def test_a_product_gone_from_production_stays_only_when_tagged(
    db: Connection, copy: bytes, tag_product: Callable[[UUID], None]
) -> None:
    load(db, copy)
    tag_product(SHIRT)

    assert load(db, edited(copy, without(SHIRT))) == 2
    assert load(db, edited(edited(copy, without(SHIRT)), without(SHOES))) == 1

    assert rows(db, "select id, listed from products order by id") == [(SHIRT, False), (BAG, True)]
    assert rows(db, "select product_id from tags") == [(SHIRT,)]


def test_a_product_production_recreated_under_a_new_id_loads(
    db: Connection, copy: bytes, tag_product: Callable[[UUID], None]
) -> None:
    load(db, copy)
    tag_product(SHIRT)
    new = product(9)
    renamed = gzip.compress(gzip.decompress(copy).replace(str(SHIRT).encode(), str(new).encode()))

    load(db, renamed)

    assert rows(db, "select id, external_id, listed from products order by id") == [
        (SHIRT, f"replaced-{SHIRT}", False),
        (SHOES, "2", True),
        (BAG, "3", True),
        (new, "1", True),
    ]


def test_labels_follow_production_except_where_labels_yaml_differs(db: Connection, copy: bytes) -> None:
    load(db, copy)

    def edit(manifest: dict[str, Any], tables: dict[str, list[dict[str, Any]]]) -> None:
        for row in tables["labels"]:
            if row["slug"] == "minimal":
                row |= {"name": "Renamed in production", "status": "hidden"}
            if row["slug"] == "coastal":
                row |= {"name": "Seaside", "definition": "By the sea.", "status": "merged", "merged_into": MINIMAL}

    load(db, edited(copy, edit), label_file(name="Pared back"))

    assert rows(db, "select slug, name, definition, status, merged_into::text from labels order by slug") == [
        ("coastal", "Seaside", "By the sea.", "merged", MINIMAL),
        ("minimal", "Pared back", "Plain and quiet.", "hidden", None),
        ("old", "Old", None, "merged", MINIMAL),
    ]


def test_a_label_slug_under_another_id_gives_way_and_keeps_what_points_to_it(
    db: Connection, copy: bytes, tag_product: Callable[[UUID], None]
) -> None:
    load(db, copy)
    tag_product(SHIRT)
    db.execute(f"insert into taste_picks (user_id, label_id) select user_id, '{COASTAL}' from tags")
    new = "01900000-0000-7000-8000-000000000019"

    load(db, gzip.compress(gzip.decompress(copy).replace(COASTAL.encode(), new.encode())))

    assert rows(db, "select id::text, slug, status from labels where name = 'Coastal' order by id") == [
        (COASTAL, f"replaced-{COASTAL}", "retired"),
        (new, "coastal", "visible"),
    ]
    assert rows(db, "select label_id::text from taste_picks") == [(COASTAL,)]


def test_a_labels_yaml_that_disagrees_with_production_on_an_id_changes_nothing(db: Connection, copy: bytes) -> None:
    with pytest.raises(LabelIdConflict):
        load(db, copy, label_file(label_id="01900000-0000-7000-8000-000000000019"))

    assert rows(db, "select count(*) from products") == [(0,)]


def test_a_copy_that_would_hide_more_than_half_the_catalog_is_refused(db: Connection, copy: bytes) -> None:
    load(db, copy)
    one_left = edited(edited(copy, without(SHIRT)), without(SHOES))

    with pytest.raises(CopyRefusedError, match="lists 1 products and this database lists 3"):
        load(db, one_left)

    assert rows(db, "select count(*) from products where listed") == [(3,)]
    db.execute("update products set listed = false")
    assert load(db, one_left) == 1


def test_columns_on_only_one_side_are_skipped(db: Connection, copy: bytes) -> None:
    def edit(manifest: dict[str, Any], tables: dict[str, list[dict[str, Any]]]) -> None:
        manifest["tables"]["products"].append("from_a_newer_production")
        manifest["tables"]["products"].remove("colors")
        for row in tables["products"]:
            row["from_a_newer_production"] = 1
            del row["colors"]

    db.execute("alter table products add column only_in_this_pr text not null default 'x'")
    try:
        assert load(db, edited(copy, edit)) == 3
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

    with pytest.raises(CopyRefusedError, match="import history"):
        load(db, copy)

    assert rows(db, "select name from sources") == [("Real",)]


@pytest.mark.parametrize("broken", ["empty", "format"])
def test_a_bad_copy_changes_nothing(db: Connection, copy: bytes, broken: str) -> None:
    def edit(manifest: dict[str, Any], tables: dict[str, list[dict[str, Any]]]) -> None:
        if broken == "format":
            manifest["format"] = 2
        else:
            tables["products"] = []

    load(db, copy)

    with pytest.raises(CopyRefusedError):
        load(db, edited(copy, edit))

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
    monkeypatch.setattr(labels, "load", label_file)
    enqueue(db, catalog_load.JOB_KIND)

    assert run_once(db, lock_conn, HANDLERS)

    assert rows(db, "select status from jobs") == [("done",)]
    assert rows(db, "select count(*) from products") == [(loaded,)]


def test_the_daily_job_warns_and_finishes_when_the_copy_is_refused(
    db: Connection,
    lock_conn: Connection,
    monkeypatch: pytest.MonkeyPatch,
    caplog: pytest.LogCaptureFixture,
) -> None:
    class Bucket:
        def get(self, key: str) -> bytes | None:
            return gzip.compress(b'{"format": 2, "tables": {}}')

    monkeypatch.setenv("RAILWAY_ENVIRONMENT_ID", "test")
    monkeypatch.setenv("PRODUCTION_ENVIRONMENT_ID", "prod")
    for name, value in {**READ_ENV, "CATALOG_COPY_READ_ENDPOINT": "https://storage.example.com"}.items():
        monkeypatch.setenv(name, value)
    monkeypatch.setattr(handlers, "S3Store", lambda settings: Bucket())
    enqueue(db, catalog_load.JOB_KIND)

    assert run_once(db, lock_conn, HANDLERS)

    assert rows(db, "select status from jobs") == [("done",)]
    assert "catalog copy not loaded: refusing" in caplog.text
