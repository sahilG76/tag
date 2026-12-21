import time
from datetime import timedelta
from uuid import UUID

from psycopg import Connection
from psycopg.rows import class_row

from tag_pipeline.jobs import (
    HEARTBEAT_INTERVAL,
    MAX_ATTEMPTS,
    MAX_RETRY_DELAY,
    STALE_AFTER,
    claim,
    complete,
    enqueue,
    enqueue_unless_pending,
    fail,
    renew,
    retry_delay,
)
from tag_pipeline.schema import Jobs


def fetch(conn: Connection, job_id: UUID) -> Jobs:
    with conn.cursor(row_factory=class_row(Jobs)) as cur:
        job = cur.execute("select * from jobs where id = %s", (job_id,)).fetchone()
    assert job is not None
    return job


def test_claim_returns_none_when_the_queue_is_empty(conn: Connection) -> None:
    assert claim(conn) is None


def test_claim_takes_a_job_inserted_from_sql(conn: Connection) -> None:
    conn.execute("insert into jobs (kind) values ('heartbeat')")

    job = claim(conn)

    assert job is not None
    assert job.kind == "heartbeat"
    assert job.status == "running"
    assert job.attempts == 1
    assert job.locked_at is not None
    assert claim(conn) is None


def test_claim_waits_for_run_after(conn: Connection) -> None:
    conn.execute("insert into jobs (kind, run_after) values ('heartbeat', now() + interval '1 minute')")

    assert claim(conn) is None


def test_claim_takes_the_earliest_job_first(conn: Connection) -> None:
    later = enqueue(conn, "heartbeat")
    earlier = conn.execute(
        "insert into jobs (kind, run_after) values ('heartbeat', now() - interval '1 minute') returning id"
    ).fetchone()
    assert earlier is not None

    first = claim(conn)
    second = claim(conn)

    assert first is not None and first.id == earlier[0]
    assert second is not None and second.id == later


def test_claim_takes_first_kinds_ahead_of_earlier_jobs(conn: Connection) -> None:
    catalog = conn.execute(
        "insert into jobs (kind, run_after) values ('copy_images', now() - interval '1 minute') returning id"
    ).fetchone()
    assert catalog is not None
    photo = enqueue(conn, "profile_photo")

    first = claim(conn, ("profile_photo",))
    second = claim(conn, ("profile_photo",))

    assert first is not None and first.id == photo
    assert second is not None and second.id == catalog[0]


def test_claim_still_waits_for_run_after_of_first_kinds(conn: Connection) -> None:
    conn.execute("insert into jobs (kind, run_after) values ('profile_photo', now() + interval '1 minute')")
    catalog = enqueue(conn, "copy_images")

    job = claim(conn, ("profile_photo",))

    assert job is not None and job.id == catalog


def test_claim_skips_rows_locked_by_another_worker(conn: Connection, database_url: str) -> None:
    locked = enqueue(conn, "heartbeat")
    free = enqueue(conn, "heartbeat")

    with Connection.connect(database_url) as other, other.transaction():
        other.execute("select 1 from jobs where id = %s for update", (locked,))
        job = claim(conn)

    assert job is not None and job.id == free


def test_claim_reclaims_a_stale_running_job(conn: Connection) -> None:
    job_id = enqueue(conn, "heartbeat")
    conn.execute(
        "update jobs set status = 'running', attempts = 1, locked_at = now() - %s - interval '1 second' where id = %s",
        (STALE_AFTER, job_id),
    )

    job = claim(conn)

    assert job is not None and job.id == job_id
    assert job.attempts == 2


def test_claim_fails_a_stale_job_out_of_attempts(conn: Connection) -> None:
    job_id = enqueue(conn, "heartbeat")
    conn.execute(
        "update jobs set status = 'running', attempts = %s, locked_at = now() - %s - interval '1 second' where id = %s",
        (MAX_ATTEMPTS, STALE_AFTER, job_id),
    )

    assert claim(conn) is None

    stored = fetch(conn, job_id)
    assert stored.status == "failed"
    assert stored.attempts == MAX_ATTEMPTS
    assert stored.locked_at is None
    assert stored.error == f"worker stopped during attempt {MAX_ATTEMPTS} of {MAX_ATTEMPTS}"


def test_stale_after_leaves_room_for_many_missed_heartbeats() -> None:
    assert STALE_AFTER >= 10 * HEARTBEAT_INTERVAL


def test_renew_moves_locked_at_forward(conn: Connection) -> None:
    enqueue(conn, "heartbeat")
    job = claim(conn)
    assert job is not None and job.locked_at is not None

    assert renew(conn, job)

    renewed = fetch(conn, job.id).locked_at
    assert renewed is not None and renewed > job.locked_at


def test_renew_after_a_lost_claim_changes_nothing(conn: Connection) -> None:
    enqueue(conn, "heartbeat")
    job = claim(conn)
    assert job is not None
    conn.execute("update jobs set locked_at = now() - %s - interval '1 second' where id = %s", (STALE_AFTER, job.id))
    reclaimed = claim(conn)
    assert reclaimed is not None

    assert not renew(conn, job)
    assert fetch(conn, job.id).locked_at == reclaimed.locked_at


def test_complete_marks_the_job_done(conn: Connection) -> None:
    enqueue(conn, "heartbeat", {"source": "test"})
    job = claim(conn)
    assert job is not None

    assert complete(conn, job)

    stored = fetch(conn, job.id)
    assert stored.status == "done"
    assert stored.payload == {"source": "test"}
    assert stored.locked_at is None


def test_complete_after_a_lost_claim_changes_nothing(conn: Connection) -> None:
    enqueue(conn, "heartbeat")
    job = claim(conn)
    assert job is not None
    conn.execute("update jobs set locked_at = now() - %s - interval '1 second' where id = %s", (STALE_AFTER, job.id))
    reclaimed = claim(conn)
    assert reclaimed is not None

    assert not complete(conn, job)
    assert fetch(conn, job.id).status == "running"


def test_fail_queues_a_retry_with_the_error(conn: Connection) -> None:
    enqueue(conn, "heartbeat")
    job = claim(conn)
    assert job is not None

    assert fail(conn, job, "boom")

    stored = fetch(conn, job.id)
    assert stored.status == "queued"
    assert stored.error == "boom"
    assert stored.locked_at is None
    assert stored.run_after >= stored.created_at + retry_delay(1)
    assert claim(conn) is None


def test_fail_strips_nul_characters_from_the_error(conn: Connection) -> None:
    enqueue(conn, "heartbeat")
    job = claim(conn)
    assert job is not None

    assert fail(conn, job, "bad\x00byte")

    assert fetch(conn, job.id).error == "badbyte"


def test_fail_gives_up_after_max_attempts(conn: Connection) -> None:
    job_id = enqueue(conn, "heartbeat")
    conn.execute("update jobs set attempts = %s where id = %s", (MAX_ATTEMPTS - 1, job_id))
    job = claim(conn)
    assert job is not None and job.attempts == MAX_ATTEMPTS

    fail(conn, job, "boom")

    assert fetch(conn, job_id).status == "failed"


def test_fail_without_retry_fails_at_once(conn: Connection) -> None:
    enqueue(conn, "heartbeat")
    job = claim(conn)
    assert job is not None

    fail(conn, job, "bad payload", retry=False)

    stored = fetch(conn, job.id)
    assert stored.status == "failed"
    assert stored.attempts == 1


def test_retry_delay_doubles_and_is_capped() -> None:
    assert retry_delay(1) == timedelta(seconds=30)
    assert retry_delay(2) == timedelta(seconds=60)
    assert retry_delay(3) == timedelta(seconds=120)
    assert retry_delay(20) == MAX_RETRY_DELAY


def test_enqueue_unless_pending_skips_a_kind_already_pending(conn: Connection) -> None:
    first = enqueue_unless_pending(conn, "sync_labels")

    assert first is not None
    assert enqueue_unless_pending(conn, "sync_labels") is None
    assert conn.execute("select count(*) from jobs").fetchone() == (1,)


def test_enqueue_unless_pending_returns_at_once_while_another_caller_holds_the_lock(
    conn: Connection, lock_conn: Connection
) -> None:
    with lock_conn.transaction():
        lock_conn.execute("select pg_advisory_xact_lock(hashtext('enqueue:sync_labels'))")
        started = time.monotonic()

        assert enqueue_unless_pending(conn, "sync_labels") is None
        assert time.monotonic() - started < 1

    assert conn.execute("select count(*) from jobs").fetchone() == (0,)
    assert enqueue_unless_pending(conn, "sync_labels") is not None
