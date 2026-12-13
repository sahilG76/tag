import threading
import time
from collections.abc import Mapping

from psycopg import Connection

from tag_pipeline.config import Settings
from tag_pipeline.handlers import HANDLERS, Handler
from tag_pipeline.jobs import PermanentJobError, enqueue
from tag_pipeline.schema import Jobs
from tag_pipeline.worker import run, run_once


def status_of(conn: Connection, kind: str) -> tuple[str, int, str | None]:
    row = conn.execute("select status, attempts, error from jobs where kind = %s", (kind,)).fetchone()
    assert row is not None
    return row[0], row[1], row[2]


def raises(error: Exception) -> Mapping[str, Handler]:
    def handler(conn: Connection, job: Jobs) -> None:
        raise error

    return {"flaky": handler}


def test_run_once_returns_false_with_nothing_queued(conn: Connection) -> None:
    assert not run_once(conn)


def test_run_once_runs_a_heartbeat(conn: Connection) -> None:
    conn.execute("insert into jobs (kind) values ('heartbeat')")

    assert run_once(conn)

    assert status_of(conn, "heartbeat") == ("done", 1, None)


def test_run_once_records_a_handler_error_and_retries(conn: Connection) -> None:
    enqueue(conn, "flaky")

    run_once(conn, raises(RuntimeError("feed timed out")))

    status, attempts, error = status_of(conn, "flaky")
    assert (status, attempts) == ("queued", 1)
    assert error is not None and "feed timed out" in error


def test_run_once_fails_a_permanent_error_without_retry(conn: Connection) -> None:
    enqueue(conn, "flaky")

    run_once(conn, raises(PermanentJobError("bad payload")))

    assert status_of(conn, "flaky")[:2] == ("failed", 1)


def test_run_once_fails_an_unknown_kind(conn: Connection) -> None:
    enqueue(conn, "no_such_kind")

    run_once(conn)

    assert status_of(conn, "no_such_kind") == ("failed", 1, "unknown job kind 'no_such_kind'")


def test_run_processes_a_job_enqueued_from_sql_until_stopped(conn: Connection, database_url: str) -> None:
    stop = threading.Event()
    worker = threading.Thread(target=run, args=(Settings(database_url=database_url), stop, HANDLERS))
    worker.start()
    try:
        conn.execute("insert into jobs (kind) values ('heartbeat')")
        deadline = time.monotonic() + 10
        while status_of(conn, "heartbeat")[0] != "done" and time.monotonic() < deadline:
            time.sleep(0.1)
    finally:
        stop.set()
        worker.join(timeout=10)

    assert status_of(conn, "heartbeat")[0] == "done"
    assert not worker.is_alive()
