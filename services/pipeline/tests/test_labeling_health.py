from collections.abc import Iterator
from datetime import UTC, date, datetime, timedelta
from decimal import Decimal
from typing import Any
from uuid import UUID

import pytest
from psycopg import Connection
from psycopg.types.json import Jsonb

from tag_pipeline import labeling, labeling_health

THIS_MONTH = datetime.now(UTC).date().replace(day=1)
MONTH_START = "date_trunc('month', now() at time zone 'utc') at time zone 'utc'"


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    conn.execute("truncate label_batches, sources, labels cascade")
    yield conn


@pytest.fixture
def source_id(db: Connection) -> UUID:
    row = db.execute(
        "insert into sources (kind, name, domain) values ('shopify', 'Example Goods', 'shop.example.com') returning id"
    ).fetchone()
    assert row is not None
    source: UUID = row[0]
    return source


def add_product(db: Connection, source_id: UUID, external_id: str, **fields: Any) -> UUID:
    values = {
        "source_id": source_id,
        "external_id": external_id,
        "title": external_id,
        "url": f"https://shop.example.com/products/{external_id}",
        "currency": "USD",
        "store_name": "Example Goods",
        "content_hash": "hash",
        "source_images": Jsonb([{"url": "https://cdn.example.com/a.jpg"}]),
        "text_imported_at": "now",
        **fields,
    }
    placeholders = ", ".join(f"%({name})s" for name in values)
    row = db.execute(
        f"insert into products ({', '.join(values)}) values ({placeholders}) returning id",
        values,
    ).fetchone()
    assert row is not None
    product_id: UUID = row[0]
    return product_id


def add_batch(
    db: Connection,
    status: str,
    created_at: str = "now()",
    cost: str | None = None,
    labeled: int | None = None,
    stop_reason: str | None = None,
    stopped_at: str = "null",
    products: tuple[UUID, ...] = (),
) -> None:
    items = [{"product_id": str(product), "content_hash": "hash", "needs_department": True} for product in products]
    db.execute(
        f"""
        insert into label_batches (label_version, items, product_count, estimated_cost_usd, status, cost_usd, labeled,
          stop_reason, stopped_at, created_at)
        values (%s, %s, 10, 0.9, %s, %s, %s, %s, {stopped_at}, {created_at})
        """,
        (labeling.LABEL_VERSION, Jsonb(items), status, cost, labeled, stop_reason),
    )


def test_a_month_counts_only_what_anthropic_charged(db: Connection) -> None:
    add_batch(db, "ended", cost="0.4", labeled=900)
    add_batch(db, "ended", MONTH_START, cost="0.1", labeled=100)
    for status in ("abandoned", "refused", "pending", "submitted"):
        add_batch(db, status)
    add_batch(db, "ended", f"{MONTH_START} - interval '1 second'", cost="0.7", labeled=50)

    this_month, last_month = labeling_health.months(db, 12)

    assert this_month == labeling_health.Month(THIS_MONTH, 1000, Decimal("0.5"))
    assert (last_month.labeled, last_month.cost_usd) == (50, Decimal("0.7"))


def test_a_month_without_batches_is_still_shown(db: Connection) -> None:
    assert labeling_health.months(db, 12) == [labeling_health.Month(date.fromisoformat(str(THIS_MONTH)), 0, Decimal(0))]


def test_backlog_counts_waiting_in_progress_and_older_labels(
    db: Connection, source_id: UUID, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(labeling, "LABEL_VERSION", 2)
    add_product(db, source_id, "new")
    add_product(db, source_id, "retry-tomorrow", label_failures=1, label_failed_at="now")
    add_product(db, source_id, "hidden", listed=False)
    add_product(db, source_id, "current", label_version=2, labeled_content_hash="hash")
    add_product(db, source_id, "older", label_version=1, labeled_content_hash="hash")
    add_batch(db, "submitted", products=(add_product(db, source_id, "sent"),))
    gave_up = add_product(db, source_id, "gave-up", label_failures=3)
    for _ in range(labeling.MAX_TRIES):
        add_batch(db, "ended", products=(gave_up,))

    assert labeling_health.backlog(db) == labeling_health.Backlog(waiting=2, in_progress=1, older_version=1)


def test_an_allowed_relabel_counts_as_waiting(db: Connection, source_id: UUID, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(labeling, "LABEL_VERSION", 2)
    add_product(db, source_id, "new")
    add_product(db, source_id, "older", label_version=1, labeled_content_hash="hash")

    monkeypatch.setenv("RELABEL_TO_VERSION", "2")

    assert labeling_health.backlog(db) == labeling_health.Backlog(waiting=2, in_progress=0, older_version=0)


def test_a_stop_shows_when_it_happened_and_clears_when_a_batch_goes_out(db: Connection, source_id: UUID) -> None:
    add_product(db, source_id, "waiting")
    assert labeling_health.current_stop(db) is None
    add_batch(
        db, "refused", "now() - interval '3 days'", stop_reason="Out of credit", stopped_at="now() - interval '1 day'"
    )

    stop = labeling_health.current_stop(db)
    assert stop is not None
    assert stop.reason == "Out of credit"
    assert timedelta(hours=23) < datetime.now(UTC) - stop.at < timedelta(hours=25)

    add_batch(db, "submitted")
    assert labeling_health.current_stop(db) is None


def test_a_stop_clears_once_nothing_is_waiting(db: Connection, source_id: UUID) -> None:
    waiting = add_product(db, source_id, "waiting")
    add_batch(db, "refused", stop_reason="Out of credit", stopped_at="now()")
    assert labeling_health.current_stop(db) is not None

    db.execute("update products set listed = false where id = %s", (waiting,))

    assert labeling_health.current_stop(db) is None


def test_a_stop_on_a_batch_that_cannot_be_read_shows_while_it_is_in_progress(db: Connection, source_id: UUID) -> None:
    sent = add_product(db, source_id, "sent")
    add_batch(db, "submitted", stop_reason="Out of credit", stopped_at="now()", products=(sent,))

    assert labeling_health.current_stop(db) is not None
