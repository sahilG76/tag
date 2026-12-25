from collections.abc import Iterator
from datetime import UTC, datetime, timedelta
from uuid import UUID, uuid7

import pytest
from psycopg import Connection

from tag_pipeline import import_health
from tag_pipeline.admin import sources
from tag_pipeline.admin.sources import NewSource
from tag_pipeline.jobs import enqueue
from tag_pipeline.schema import ImportRuns

NOW = datetime(2026, 12, 15, 7, tzinfo=UTC)


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    conn.execute("truncate sources cascade")
    yield conn


def _source(db: Connection, name: str = "Brand") -> UUID:
    return sources.add_source(
        db, NewSource(kind="shopify", name=name, domain=f"{name.lower().replace(' ', '-')}.example.com")
    ).id


def _run(db: Connection, source_id: UUID, days_ago: int, invalid: int = 0) -> None:
    started_at = NOW - timedelta(days=days_ago)
    db.execute(
        """
        insert into import_runs (
          source_id, started_at, finished_at, seen, dropped, inserted, changed, invalid, unavailable
        )
        values (%s, %s, %s, 10, 0, 1, 2, %s, 3)
        """,
        (source_id, started_at, started_at + timedelta(minutes=1), invalid),
    )


def _job_error(db: Connection, source_id: UUID, status: str, error: str | None, kind: str = "import_source") -> UUID:
    job_id = enqueue(db, kind, {"source_id": str(source_id)})
    db.execute("update jobs set status = %s, error = %s, attempts = 2 where id = %s", (status, error, job_id))
    return job_id


def _row(seen: int, dropped: int, invalid: int) -> ImportRuns:
    return ImportRuns(
        id=uuid7(),
        source_id=uuid7(),
        started_at=NOW,
        finished_at=NOW,
        seen=seen,
        dropped=dropped,
        inserted=0,
        changed=0,
        invalid=invalid,
        unavailable=0,
    )


def test_failed_validation_counts_invalid_and_dropped_products() -> None:
    assert import_health.failed_validation(_row(seen=95, dropped=5, invalid=15)) == (20, 0.2)
    assert import_health.failed_validation(_row(seen=0, dropped=0, invalid=0)) == (0, 0.0)


def test_recent_runs_are_the_latest_per_source(db: Connection) -> None:
    first, second, never = _source(db, "First"), _source(db, "Second"), _source(db, "Never")
    for days_ago in range(4):
        _run(db, first, days_ago, invalid=days_ago)
    _run(db, second, 0)

    runs = import_health.recent_runs(db, per_source=2)

    assert never not in runs
    assert [run.invalid for run in runs[first]] == [0, 1]
    assert [(run.seen, run.inserted, run.changed, run.unavailable) for run in runs[second]] == [(10, 1, 2, 3)]


def test_recent_errors_are_import_jobs_that_failed_or_are_retrying(db: Connection) -> None:
    source_id = _source(db)
    failed = _job_error(db, source_id, "failed", "Traceback (most recent call last):\n  ...\nPermanentJobError: 404\n")
    retrying = _job_error(
        db,
        source_id,
        "queued",
        "Traceback:\nhttpx.HTTPStatusError: Server error '503'\nFor more information check: x\n",
    )
    _job_error(db, source_id, "done", None)
    _job_error(db, source_id, "failed", "boom", kind="copy_images")

    errors = import_health.recent_errors(db, per_source=5)

    assert [(e.job_id, e.status, e.summary) for e in errors[source_id]] == [
        (retrying, "queued", "httpx.HTTPStatusError: Server error '503'"),
        (failed, "failed", "PermanentJobError: 404"),
    ]


def test_recent_errors_are_limited_per_source(db: Connection) -> None:
    source_id = _source(db)
    for _ in range(3):
        _job_error(db, source_id, "failed", "boom")

    assert len(import_health.recent_errors(db, per_source=2)[source_id]) == 2


def test_an_error_without_an_exception_line_is_summarized_by_its_last_line(db: Connection) -> None:
    source_id = _source(db)
    _job_error(db, source_id, "failed", "worker stopped during attempt 5 of 5\n")

    assert import_health.recent_errors(db, per_source=1)[source_id][0].summary == "worker stopped during attempt 5 of 5"


def test_errors_from_before_the_latest_run_are_hidden(db: Connection) -> None:
    source_id = _source(db)
    old = _job_error(db, source_id, "failed", "PermanentJobError: 404")
    db.execute("update jobs set created_at = %s where id = %s", (NOW - timedelta(days=3), old))
    _run(db, source_id, days_ago=1)
    new = _job_error(db, source_id, "failed", "PermanentJobError: 503")
    db.execute("update jobs set created_at = %s where id = %s", (NOW, new))

    assert [e.job_id for e in import_health.recent_errors(db, per_source=5)[source_id]] == [new]


def test_product_counts_are_per_source(db: Connection) -> None:
    source_id, empty = _source(db, "Brand"), _source(db, "Empty")
    for number, (listed, label_version) in enumerate([(True, 1), (True, None), (False, 1), (False, None), (True, 1)]):
        db.execute(
            """
            insert into products (source_id, external_id, title, store_name, url, currency, listed, label_version)
            values (%s, %s, 'Shirt', 'Brand', 'https://brand.example.com/', 'USD', %s, %s)
            """,
            (source_id, str(number), listed, label_version),
        )

    counts = import_health.product_counts(db)

    assert counts[source_id] == import_health.ProductCounts(shown=3, hidden=2, labeled=2)
    assert empty not in counts
