from collections.abc import Sequence
from datetime import UTC, datetime
from uuid import UUID

import pytest
from psycopg import Connection
from pydantic import JsonValue, TypeAdapter

from tag_pipeline import handlers, images, storage
from tag_pipeline.jobs import PermanentJobError, enqueue
from tag_pipeline.schema import Jobs

pytestmark = pytest.mark.usefixtures("in_production")


def job(conn: Connection, kind: str, payload: JsonValue) -> Jobs:
    job_id = enqueue(conn, kind, payload)
    row = conn.execute("select * from jobs where id = %s", (job_id,)).fetchone()
    assert row is not None
    columns = [c.name for c in conn.execute("select * from jobs limit 0").description or []]
    return Jobs(**dict(zip(columns, row, strict=True)))


class NoStore:
    def exists(self, key: str) -> bool:
        return False

    def put(self, key: str, body: bytes) -> None:
        pass

    def get(self, key: str) -> bytes | None:
        return None

    def delete(self, keys: Sequence[str]) -> None:
        pass


@pytest.fixture(autouse=True)
def no_bucket(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(storage.BucketSettings, "from_env", classmethod(lambda cls: None))
    monkeypatch.setattr(handlers, "S3Store", lambda settings: NoStore())


STARTED = datetime(2026, 12, 20, 12, 0, tzinfo=UTC)


def queued_cursor(conn: Connection) -> images.CopyCursor:
    row = conn.execute("select payload from jobs where status = 'queued' order by run_after desc limit 1").fetchone()
    assert row is not None
    return TypeAdapter(images.CopyCursor).validate_python(row[0])


def test_a_full_batch_enqueues_the_next_one(conn: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    last = images.CopyCursor(has_image=True, before=UUID("01900000-0000-7000-8000-000000000001"), started_at=STARTED)
    seen: list[images.CopyCursor | None] = []

    def batch(conn: Connection, store: object, cursor: images.CopyCursor | None) -> images.CopyReport:
        seen.append(cursor)
        return images.CopyReport(copied=100, failed=0, deferred=0, next=last)

    monkeypatch.setattr(images, "copy_batch", batch)
    before = "01900000-0000-7000-8000-000000000000"

    handlers.HANDLERS["copy_images"](
        conn, job(conn, "copy_images", {"has_image": False, "before": before, "started_at": STARTED.isoformat()})
    )

    assert seen == [images.CopyCursor(has_image=False, before=UUID(before), started_at=STARTED)]
    assert queued_cursor(conn) == last


def test_a_new_run_is_queued_from_the_top(conn: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    restart = images.CopyCursor(has_image=False, before=None, started_at=STARTED)
    monkeypatch.setattr(
        images,
        "copy_batch",
        lambda conn, store, cursor: images.CopyReport(copied=0, failed=0, deferred=0, next=restart),
    )

    handlers.HANDLERS["copy_images"](conn, job(conn, "copy_images", {}))

    assert queued_cursor(conn) == restart


def test_a_job_queued_by_the_id_order_version_starts_from_the_top(
    conn: Connection, monkeypatch: pytest.MonkeyPatch
) -> None:
    seen: list[images.CopyCursor | None] = []

    def batch(conn: Connection, store: object, cursor: images.CopyCursor | None) -> images.CopyReport:
        seen.append(cursor)
        return images.CopyReport(copied=1, failed=0, deferred=0, next=None)

    monkeypatch.setattr(images, "copy_batch", batch)

    handlers.HANDLERS["copy_images"](conn, job(conn, "copy_images", {"after": "01900000-0000-7000-8000-000000000000"}))

    assert seen == [None]


def test_the_last_batch_enqueues_nothing(conn: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(
        images,
        "copy_batch",
        lambda conn, store, cursor: images.CopyReport(copied=3, failed=0, deferred=0, next=None),
    )
    current = job(conn, "copy_images", {})

    handlers.HANDLERS["copy_images"](conn, current)

    assert conn.execute("select count(*) from jobs where id <> %s", (current.id,)).fetchone() == (0,)


def test_an_invalid_cursor_fails_without_retrying(conn: Connection) -> None:
    with pytest.raises(PermanentJobError):
        handlers.HANDLERS["copy_images"](
            conn, job(conn, "copy_images", {"has_image": False, "before": "nope", "started_at": STARTED.isoformat()})
        )
