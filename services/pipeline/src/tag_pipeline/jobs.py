"""The `jobs` queue: enqueue, claim with `FOR UPDATE SKIP LOCKED`, complete and fail with retries."""

from collections.abc import Sequence
from datetime import datetime, timedelta
from uuid import UUID

from psycopg import Connection
from psycopg.rows import class_row
from psycopg.types.json import Jsonb
from pydantic import JsonValue

from tag_pipeline.schema import Jobs

MAX_ATTEMPTS = 5
HEARTBEAT_INTERVAL = timedelta(seconds=30)
STALE_AFTER = timedelta(minutes=15)
FIRST_RETRY_DELAY = timedelta(seconds=30)
MAX_RETRY_DELAY = timedelta(hours=1)


class PermanentJobError(Exception):
    """A job failure that retrying cannot fix. The job fails without further attempts."""


def enqueue(
    conn: Connection,
    kind: str,
    payload: JsonValue | None = None,
    run_after: datetime | None = None,
) -> UUID:
    """Add a queued job.

    Args:
        conn: Database connection.
        kind: Job kind, a key of the worker's handlers.
        payload: JSON payload passed to the handler, `{}` when omitted.
        run_after: Earliest time the job may run, now when omitted.

    Returns:
        The new job's id.
    """
    row = conn.execute(
        "insert into jobs (kind, payload, run_after) values (%s, %s, coalesce(%s, now())) returning id",
        (kind, Jsonb({} if payload is None else payload), run_after),
    ).fetchone()
    assert row is not None
    job_id: UUID = row[0]
    return job_id


def enqueue_unless_pending(conn: Connection, kind: str) -> UUID | None:
    """Enqueue a job of `kind` unless one is already queued or running.

    An advisory lock on the kind makes concurrent callers enqueue at most one job. It is only tried, never
    waited for: a caller that finds it held returns at once, since the holder is enqueuing the same kind.

    Args:
        conn: Database connection in autocommit mode.
        kind: Job kind, a key of the worker's handlers.

    Returns:
        The new job's id, or None when one was already pending or another caller held the lock.
    """
    with conn.transaction():
        locked = conn.execute("select pg_try_advisory_xact_lock(hashtext(%s))", (f"enqueue:{kind}",)).fetchone()
        if not (locked and locked[0]):
            return None
        pending = conn.execute(
            "select exists (select 1 from jobs where kind = %s and status in ('queued', 'running'))",
            (kind,),
        ).fetchone()
        if pending and pending[0]:
            return None
        return enqueue(conn, kind)


def claim(conn: Connection, first_kinds: Sequence[str] = (), only_kinds: Sequence[str] | None = None) -> Jobs | None:
    """Claim the next runnable job and mark it running.

    Runnable means queued with `run_after` in the past, or running with a lock older than
    `STALE_AFTER` (its worker died) and attempts left. A stale job out of attempts is marked
    failed instead. Rows locked by another worker are skipped. Runnable jobs of `first_kinds` go
    before all others; within each group the earliest `run_after` goes first.

    Args:
        conn: Database connection.
        first_kinds: Job kinds claimed ahead of every other kind.
        only_kinds: The only job kinds to claim; every kind when None.

    Returns:
        The claimed job, with `attempts` already counting this run, or None when nothing is runnable.
    """
    with conn.transaction(), conn.cursor(row_factory=class_row(Jobs)) as cur:
        cur.execute(
            """
            update jobs
            set status = 'failed', locked_at = null,
                error = 'worker stopped during attempt ' || attempts || ' of ' || %(max)s
            where id in (
              select id from jobs
              where status = 'running' and locked_at < now() - %(stale)s and attempts >= %(max)s
              for update skip locked
            )
            """,
            {"max": MAX_ATTEMPTS, "stale": STALE_AFTER},
        )
        return cur.execute(
            """
            update jobs
            set status = 'running', attempts = attempts + 1, locked_at = clock_timestamp()
            where id = (
              select id from jobs
              where ((status = 'queued' and run_after <= now())
                 or (status = 'running' and locked_at < now() - %(stale)s and attempts < %(max)s))
                and (%(only)s::text[] is null or kind = any(%(only)s::text[]))
              order by kind = any(%(first)s::text[]) desc, run_after
              limit 1
              for update skip locked
            )
            returning *
            """,
            {
                "max": MAX_ATTEMPTS,
                "stale": STALE_AFTER,
                "first": list(first_kinds),
                "only": None if only_kinds is None else list(only_kinds),
            },
        ).fetchone()


def renew(conn: Connection, job: Jobs) -> bool:
    """Move a claimed job's `locked_at` to now, so it does not go stale while its handler runs.

    Args:
        conn: Database connection, not the one the handler is using.
        job: The job as `claim` returned it.

    Returns:
        False when the claim was lost.
    """
    cur = conn.execute(
        "update jobs set locked_at = clock_timestamp() where id = %s and attempts = %s and status = 'running'",
        (job.id, job.attempts),
    )
    return cur.rowcount == 1


def complete(conn: Connection, job: Jobs) -> bool:
    """Mark a claimed job done.

    Args:
        conn: Database connection.
        job: The job as `claim` returned it.

    Returns:
        False when the claim was lost (the job went stale and another worker took it).
    """
    cur = conn.execute(
        """
        update jobs set status = 'done', locked_at = null, error = null
        where id = %s and attempts = %s and status = 'running'
        """,
        (job.id, job.attempts),
    )
    return cur.rowcount == 1


def retry_delay(attempts: int) -> timedelta:
    """Delay before the next attempt: doubles from `FIRST_RETRY_DELAY`, capped at `MAX_RETRY_DELAY`.

    Args:
        attempts: Attempts made so far, at least 1.

    Returns:
        How long to wait before the job runs again.
    """
    delay: timedelta = FIRST_RETRY_DELAY * 2 ** (attempts - 1)
    return min(delay, MAX_RETRY_DELAY)


def fail(conn: Connection, job: Jobs, error: str, *, retry: bool = True) -> bool:
    """Record a claimed job's error, and queue it again unless it is out of attempts.

    Args:
        conn: Database connection.
        job: The job as `claim` returned it.
        error: Error text to store on the job. NUL characters, which Postgres text rejects, are removed.
        retry: False to fail the job now, whatever its attempts.

    Returns:
        False when the claim was lost (the job went stale and another worker took it).
    """
    error = error.replace("\x00", "")
    if retry and job.attempts < MAX_ATTEMPTS:
        cur = conn.execute(
            """
            update jobs set status = 'queued', run_after = now() + %s, locked_at = null, error = %s
            where id = %s and attempts = %s and status = 'running'
            """,
            (retry_delay(job.attempts), error, job.id, job.attempts),
        )
    else:
        cur = conn.execute(
            """
            update jobs set status = 'failed', locked_at = null, error = %s
            where id = %s and attempts = %s and status = 'running'
            """,
            (error, job.id, job.attempts),
        )
    return cur.rowcount == 1
