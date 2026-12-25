from collections.abc import Callable, Iterator
from uuid import UUID

import pytest
from psycopg import Connection

from tag_pipeline import config, store_cap
from tag_pipeline.jobs import enqueue
from tag_pipeline.worker import run_once


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    conn.execute("truncate sources cascade")
    yield conn


@pytest.fixture(autouse=True)
def small_cap(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(config, "STORE_PRODUCT_CAP", 3)
    monkeypatch.setattr(store_cap, "HIDE_BATCH_SIZE", 2)


def add_source(db: Connection, name: str, status: str = "active") -> UUID:
    row = db.execute(
        "insert into sources (kind, name, domain, status) values ('shopify', %s, %s, %s) returning id",
        (name, f"{name}.example.com", status),
    ).fetchone()
    assert row is not None
    source_id: UUID = row[0]
    return source_id


def add_products(
    db: Connection, source_id: UUID, *names: str, days_ago: int = 0, availability: str = "available"
) -> None:
    for name in names:
        db.execute(
            """
            insert into products (source_id, external_id, title, store_name, url, price_cents, currency, availability,
              source_images, first_seen_at, last_seen_at)
            values (%s, %s, %s, 'Store', 'https://shop.example.com/p', 1000, 'USD', %s,
              '[{"url": "https://cdn.example.com/a.jpg"}]', date_trunc('day', now()) - make_interval(days => %s),
              date_trunc('day', now()))
            """,
            (source_id, name, name, availability, days_ago),
        )


@pytest.fixture
def tag(db: Connection, tag_product: Callable[[UUID], None]) -> Callable[[str], None]:
    def by_name(name: str) -> None:
        row = db.execute("select id from products where external_id = %s", (name,)).fetchone()
        assert row is not None
        tag_product(row[0])

    return by_name


def shown(db: Connection, source_id: UUID) -> set[str]:
    rows = db.execute("select external_id from products where source_id = %s and listed", (source_id,))
    return {row[0] for row in rows}


def test_keeps_the_newest_in_stock_products(db: Connection) -> None:
    source_id = add_source(db, "big")
    add_products(db, source_id, "old-1", "old-2", "old-3", "old-4", days_ago=5)
    add_products(db, source_id, "new-sold-out", availability="unavailable")
    add_products(db, source_id, "new")

    assert store_cap.enforce(db, source_id) == 3
    assert shown(db, source_id) == {"new", "old-1", "old-2"}

    assert store_cap.enforce(db, source_id) == 0
    assert shown(db, source_id) == {"new", "old-1", "old-2"}
    assert db.execute("select count(*) from products").fetchone() == (6,)


def test_tagged_products_are_never_hidden_even_over_the_cap(db: Connection, tag: Callable[[str], None]) -> None:
    source_id = add_source(db, "big")
    add_products(db, source_id, "a", "b", "c", "d", days_ago=9)
    add_products(db, source_id, "new")
    for name in ("a", "b", "c", "d"):
        tag(name)

    store_cap.enforce(db, source_id)

    assert shown(db, source_id) == {"a", "b", "c", "d"}


def test_a_hidden_product_tagged_since_is_shown_again(db: Connection, tag: Callable[[str], None]) -> None:
    source_id = add_source(db, "big")
    add_products(db, source_id, "a", "b", "c", "d")
    store_cap.enforce(db, source_id)
    assert shown(db, source_id) == {"a", "b", "c"}
    tag("d")

    store_cap.enforce(db, source_id)

    assert shown(db, source_id) == {"a", "b", "d"}


def test_a_tagged_product_that_cannot_be_listed_stays_unlisted(db: Connection, tag: Callable[[str], None]) -> None:
    source_id = add_source(db, "small")
    add_products(db, source_id, "broken")
    db.execute("update products set price_cents = null, listed = false")
    tag("broken")

    store_cap.enforce(db, source_id)

    assert shown(db, source_id) == set()


def test_the_job_caps_every_source_and_leaves_small_ones_alone(db: Connection, lock_conn: Connection) -> None:
    big, paused, small = add_source(db, "big"), add_source(db, "paused", "paused"), add_source(db, "small")
    for source_id in (big, paused):
        add_products(db, source_id, *(f"{source_id}-{n}" for n in range(8)))
    add_products(db, small, "in-stock")
    add_products(db, small, "sold-out", availability="unavailable")
    enqueue(db, store_cap.JOB_KIND)

    assert run_once(db, lock_conn)

    assert db.execute("select status, error from jobs").fetchone() == ("done", None)
    assert [len(shown(db, source_id)) for source_id in (big, paused, small)] == [3, 3, 2]
