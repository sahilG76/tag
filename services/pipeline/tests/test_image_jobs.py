from collections.abc import Sequence
from uuid import UUID

import pytest
from psycopg import Connection
from pydantic import JsonValue

from tag_pipeline import handlers, images, storage
from tag_pipeline.jobs import PermanentJobError, enqueue
from tag_pipeline.schema import Jobs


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


def test_a_full_batch_enqueues_the_next_one(conn: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    last = UUID("01900000-0000-7000-8000-000000000001")
    seen: list[UUID | None] = []

    def batch(conn: Connection, store: object, after: UUID | None) -> images.CopyReport:
        seen.append(after)
        return images.CopyReport(copied=100, failed=0, deferred=0, next_after=last)

    monkeypatch.setattr(images, "copy_batch", batch)
    after = "01900000-0000-7000-8000-000000000000"

    handlers.HANDLERS["copy_images"](conn, job(conn, "copy_images", {"after": after}))

    assert seen == [UUID(after)]
    queued = conn.execute("select payload from jobs where status = 'queued' order by run_after desc limit 1").fetchone()
    assert queued == ({"after": str(last)},)


def test_the_last_batch_enqueues_nothing(conn: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(
        images,
        "copy_batch",
        lambda conn, store, after: images.CopyReport(copied=3, failed=0, deferred=0, next_after=None),
    )
    current = job(conn, "copy_images", {})

    handlers.HANDLERS["copy_images"](conn, current)

    assert conn.execute("select count(*) from jobs where id <> %s", (current.id,)).fetchone() == (0,)


def test_an_invalid_after_fails_without_retrying(conn: Connection) -> None:
    with pytest.raises(PermanentJobError):
        handlers.HANDLERS["copy_images"](conn, job(conn, "copy_images", {"after": "nope"}))
