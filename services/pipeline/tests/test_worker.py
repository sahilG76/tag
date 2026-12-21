import logging
import threading
import time
from collections.abc import Callable, Mapping, Sequence
from datetime import datetime

import psycopg
import pytest
from psycopg import Connection

from tag_pipeline import worker
from tag_pipeline.config import Settings
from tag_pipeline.handlers import HANDLERS, Handler
from tag_pipeline.jobs import MAX_ATTEMPTS, PermanentJobError, claim, complete, enqueue
from tag_pipeline.liveness import Liveness
from tag_pipeline.schema import Jobs
from tag_pipeline.worker import ConnectionLost, connect, run, run_lanes, run_once, watch


def status_of(conn: Connection, kind: str) -> tuple[str, int, str | None]:
    row = conn.execute("select status, attempts, error from jobs where kind = %s", (kind,)).fetchone()
    assert row is not None
    return row[0], row[1], row[2]


def raises(error: Exception) -> Mapping[str, Handler]:
    def handler(conn: Connection, job: Jobs) -> None:
        raise error

    return {"flaky": handler}


def wait_for(condition: Callable[[], bool], timeout: float = 10) -> None:
    deadline = time.monotonic() + timeout
    while not condition() and time.monotonic() < deadline:
        time.sleep(0.05)


def test_run_once_returns_false_with_nothing_queued(conn: Connection, lock_conn: Connection) -> None:
    assert not run_once(conn, lock_conn)


def test_run_once_runs_a_heartbeat(conn: Connection, lock_conn: Connection) -> None:
    conn.execute("insert into jobs (kind) values ('heartbeat')")

    assert run_once(conn, lock_conn)

    assert status_of(conn, "heartbeat") == ("done", 1, None)


def test_run_once_renews_the_lock_while_a_long_handler_runs(conn: Connection, lock_conn: Connection) -> None:
    enqueue(conn, "slow")
    seen: list[datetime] = []
    liveness = Liveness(60)

    def slow(handler_conn: Connection, job: Jobs) -> None:
        assert job.locked_at is not None
        seen.append(job.locked_at)
        time.sleep(0.5)
        row = handler_conn.execute("select locked_at from jobs where id = %s", (job.id,)).fetchone()
        assert row is not None
        seen.append(row[0])

    before = liveness.age_seconds()
    run_once(conn, lock_conn, {"slow": slow}, heartbeat_seconds=0.1, liveness=liveness)

    assert seen[1] > seen[0]
    assert liveness.age_seconds() < before + 0.5
    assert status_of(conn, "slow") == ("done", 1, None)


def test_run_once_records_a_handler_error_and_retries(conn: Connection, lock_conn: Connection) -> None:
    enqueue(conn, "flaky")

    run_once(conn, lock_conn, raises(RuntimeError("feed timed out")))

    status, attempts, error = status_of(conn, "flaky")
    assert (status, attempts) == ("queued", 1)
    assert error is not None and "feed timed out" in error


def test_run_once_stores_an_error_containing_a_nul_byte(conn: Connection, lock_conn: Connection) -> None:
    enqueue(conn, "flaky")

    run_once(conn, lock_conn, raises(RuntimeError("bad\x00byte")))

    status, _, error = status_of(conn, "flaky")
    assert status == "queued"
    assert error is not None and "badbyte" in error


def test_run_once_logs_an_error_it_cannot_record(
    conn: Connection, lock_conn: Connection, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture
) -> None:
    def broken_fail(*args: object, **kwargs: object) -> bool:
        raise psycopg.DataError("cannot store error")

    monkeypatch.setattr(worker, "fail", broken_fail)
    enqueue(conn, "flaky")

    assert run_once(conn, lock_conn, raises(RuntimeError("feed timed out")))

    assert "failure could not be recorded" in caplog.text
    assert "feed timed out" in caplog.text


def test_run_once_fails_a_permanent_error_without_retry(conn: Connection, lock_conn: Connection) -> None:
    enqueue(conn, "flaky")

    run_once(conn, lock_conn, raises(PermanentJobError("bad payload")))

    assert status_of(conn, "flaky")[:2] == ("failed", 1)


def test_run_once_releases_an_unknown_kind_for_retry(conn: Connection, lock_conn: Connection) -> None:
    enqueue(conn, "no_such_kind")

    run_once(conn, lock_conn)

    assert status_of(conn, "no_such_kind") == ("queued", 1, "unknown job kind 'no_such_kind'")
    run_after = conn.execute("select run_after > now() from jobs where kind = 'no_such_kind'").fetchone()
    assert run_after == (True,)


def test_run_once_fails_an_unknown_kind_once_out_of_attempts(conn: Connection, lock_conn: Connection) -> None:
    enqueue(conn, "no_such_kind")
    conn.execute("update jobs set attempts = %s - 1 where kind = 'no_such_kind'", (MAX_ATTEMPTS,))

    run_once(conn, lock_conn)

    assert status_of(conn, "no_such_kind") == ("failed", MAX_ATTEMPTS, "unknown job kind 'no_such_kind'")


def test_run_processes_a_job_enqueued_from_sql_until_stopped(conn: Connection, database_url: str) -> None:
    stop = threading.Event()
    liveness = Liveness(60)
    thread = threading.Thread(target=run, args=(Settings(database_url=database_url), stop, HANDLERS, liveness))
    thread.start()
    try:
        conn.execute("insert into jobs (kind) values ('heartbeat')")
        wait_for(lambda: status_of(conn, "heartbeat")[0] == "done")
    finally:
        stop.set()
        thread.join(timeout=10)

    assert status_of(conn, "heartbeat")[0] == "done"
    assert liveness.is_fresh()
    assert not thread.is_alive()


def test_run_once_claims_only_the_given_kinds(conn: Connection, lock_conn: Connection) -> None:
    enqueue(conn, "heartbeat")

    assert not run_once(conn, lock_conn, only_kinds=("profile_photo",))
    assert status_of(conn, "heartbeat")[0] == "queued"


def test_run_lanes_processes_a_profile_photo_while_a_copy_images_chain_runs(
    conn: Connection, database_url: str
) -> None:
    release = threading.Event()
    copying = threading.Event()

    def copy_images(handler_conn: Connection, job: Jobs) -> None:
        copying.set()
        release.wait(30)

    handlers: dict[str, Handler] = {"copy_images": copy_images, "profile_photo": lambda handler_conn, job: None}
    enqueue(conn, "copy_images")
    enqueue(conn, "copy_images")
    stop = threading.Event()
    livenesses = (Liveness(60), Liveness(60))
    thread = threading.Thread(target=run_lanes, args=(Settings(database_url=database_url), stop, handlers, livenesses))
    thread.start()
    try:
        assert copying.wait(10)
        queued_at = time.monotonic()
        enqueue(conn, "profile_photo")
        wait_for(lambda: status_of(conn, "profile_photo")[0] == "done")
        waited = time.monotonic() - queued_at
        copy_statuses = sorted(row[0] for row in conn.execute("select status from jobs where kind = 'copy_images'"))
    finally:
        release.set()
        stop.set()
        thread.join(timeout=60)

    assert status_of(conn, "profile_photo")[0] == "done"
    assert waited < 10
    assert copy_statuses == ["queued", "running"]
    assert all(liveness.is_fresh() for liveness in livenesses)
    assert not thread.is_alive()


def test_run_keeps_going_when_the_jobs_table_is_missing(
    unmigrated_database_url: str, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture
) -> None:
    monkeypatch.setattr(worker, "RECONNECT_DELAY_SECONDS", 0.05)
    stop = threading.Event()
    thread = threading.Thread(target=run, args=(Settings(database_url=unmigrated_database_url), stop))
    with caplog.at_level(logging.ERROR, logger="tag_pipeline.worker"):
        thread.start()
        wait_for(lambda: caplog.text.count("worker loop error") >= 2)
        alive = thread.is_alive()
        stop.set()
        thread.join(timeout=10)

    assert alive
    assert 'relation "jobs" does not exist' in caplog.text
    assert not thread.is_alive()


def terminate(admin: Connection, victim: Connection) -> None:
    admin.execute("select pg_terminate_backend(%s)", (victim.info.backend_pid,))


def test_run_once_raises_connection_lost_when_lock_conn_dies_mid_job(
    conn: Connection, lock_conn: Connection, database_url: str
) -> None:
    enqueue(conn, "slow")

    def slow(handler_conn: Connection, job: Jobs) -> None:
        terminate(handler_conn, lock_conn)
        time.sleep(0.3)

    with pytest.raises(ConnectionLost) as lost:
        run_once(conn, lock_conn, {"slow": slow}, heartbeat_seconds=0.05)

    assert status_of(conn, "slow")[0] == "running"
    with psycopg.connect(database_url, autocommit=True) as fresh:
        lost.value.outcome(fresh)
    assert status_of(conn, "slow") == ("done", 1, None)


def test_run_records_a_failure_with_backoff_after_conn_dies_in_the_handler(
    conn: Connection, database_url: str, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(worker, "RECONNECT_DELAY_SECONDS", 0.05)

    def dies(handler_conn: Connection, job: Jobs) -> None:
        terminate(conn, handler_conn)
        handler_conn.execute("select 1")

    stop = threading.Event()
    thread = threading.Thread(target=run, args=(Settings(database_url=database_url), stop, {"dies": dies}))
    thread.start()
    try:
        enqueue(conn, "dies")
        wait_for(lambda: status_of(conn, "dies")[0] == "queued" and status_of(conn, "dies")[2] is not None)
    finally:
        stop.set()
        thread.join(timeout=10)

    status, attempts, error = status_of(conn, "dies")
    assert (status, attempts) == ("queued", 1)
    assert error is not None and "terminat" in error
    row = conn.execute("select run_after > now() from jobs where kind = 'dies'").fetchone()
    assert row == (True,)
    assert not thread.is_alive()


def test_run_survives_a_non_database_error_from_claim(
    conn: Connection,
    database_url: str,
    monkeypatch: pytest.MonkeyPatch,
    caplog: pytest.LogCaptureFixture,
) -> None:
    monkeypatch.setattr(worker, "RECONNECT_DELAY_SECONDS", 0.05)
    calls = 0

    def flaky_claim(
        claim_conn: Connection, first_kinds: Sequence[str] = (), only_kinds: Sequence[str] | None = None
    ) -> Jobs | None:
        nonlocal calls
        calls += 1
        if calls == 1:
            raise ValueError("row did not validate")
        return claim(claim_conn, first_kinds, only_kinds)

    monkeypatch.setattr(worker, "claim", flaky_claim)
    enqueue(conn, "heartbeat")
    stop = threading.Event()
    thread = threading.Thread(target=run, args=(Settings(database_url=database_url), stop))
    with caplog.at_level(logging.ERROR, logger="tag_pipeline.worker"):
        thread.start()
        try:
            wait_for(lambda: status_of(conn, "heartbeat")[0] == "done")
        finally:
            stop.set()
            thread.join(timeout=10)

    assert "row did not validate" in caplog.text
    assert status_of(conn, "heartbeat")[0] == "done"
    assert not thread.is_alive()


def test_connect_sets_timeouts_and_keepalives(database_url: str) -> None:
    with connect(database_url) as connection:
        parameters = connection.info.get_parameters()
        timeout = connection.execute("show statement_timeout").fetchone()

    assert connection.autocommit
    assert parameters["connect_timeout"] == "10"
    assert parameters["keepalives"] == "1"
    assert parameters["keepalives_idle"] == "30"
    assert timeout == ("5min",)


class FakeClock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now


def test_watch_exits_when_liveness_goes_stale() -> None:
    clock = FakeClock()
    liveness = Liveness(60, clock)
    exits: list[int] = []
    stop = threading.Event()
    thread = threading.Thread(target=watch, args=(liveness, stop, exits.append, 0.01))
    thread.start()
    time.sleep(0.05)
    assert exits == []

    clock.now += 61
    thread.join(timeout=5)

    assert exits == [1]
    assert not thread.is_alive()


def test_run_once_raises_connection_lost_when_recording_the_result_breaks_conn(
    conn: Connection, lock_conn: Connection, database_url: str, monkeypatch: pytest.MonkeyPatch
) -> None:
    def complete_on_dead_conn(record_conn: Connection, job: Jobs) -> bool:
        terminate(lock_conn, record_conn)
        return complete(record_conn, job)

    monkeypatch.setattr(worker, "complete", complete_on_dead_conn)
    enqueue(conn, "heartbeat")
    with psycopg.connect(database_url, autocommit=True) as work_conn:
        with pytest.raises(ConnectionLost) as lost:
            run_once(work_conn, lock_conn)
        assert work_conn.broken

    monkeypatch.setattr(worker, "complete", complete)
    assert status_of(conn, "heartbeat")[0] == "running"
    lost.value.outcome(conn)
    assert status_of(conn, "heartbeat") == ("done", 1, None)


def stops_then_dies(conn: Connection, stop: threading.Event, then: Callable[[], None] = lambda: None) -> Handler:
    def handler(handler_conn: Connection, job: Jobs) -> None:
        stop.set()
        then()
        terminate(conn, handler_conn)
        handler_conn.execute("select 1")

    return handler


def test_run_records_a_pending_result_before_exiting_on_stop(conn: Connection, database_url: str) -> None:
    stop = threading.Event()
    enqueue(conn, "dies")

    run(Settings(database_url=database_url), stop, {"dies": stops_then_dies(conn, stop)})

    status, attempts, error = status_of(conn, "dies")
    assert (status, attempts) == ("queued", 1)
    assert error is not None and "terminat" in error


def test_run_logs_a_pending_result_it_cannot_record_before_exiting(
    conn: Connection, database_url: str, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture
) -> None:
    def unreachable(database_url: str) -> Connection:
        raise psycopg.OperationalError("database unreachable")

    stop = threading.Event()
    job_id = enqueue(conn, "dies")
    handler = stops_then_dies(conn, stop, lambda: monkeypatch.setattr(worker, "connect", unreachable))

    with caplog.at_level(logging.ERROR, logger="tag_pipeline.worker"):
        run(Settings(database_url=database_url), stop, {"dies": handler})

    assert status_of(conn, "dies")[0] == "running"
    assert f"job {job_id} (dies) result could not be recorded before exit" in caplog.text
    assert "database unreachable" in caplog.text


def test_enqueue_startup_jobs_enqueues_sync_labels_once(conn: Connection, database_url: str) -> None:
    settings = Settings(database_url=database_url)

    worker.enqueue_startup_jobs(settings)
    worker.enqueue_startup_jobs(settings)

    assert conn.execute("select kind, status from jobs").fetchall() == [("sync_labels", "queued")]


def test_enqueue_startup_jobs_logs_an_unmigrated_database(
    unmigrated_database_url: str, caplog: pytest.LogCaptureFixture
) -> None:
    with caplog.at_level(logging.ERROR, logger="tag_pipeline.worker"):
        worker.enqueue_startup_jobs(Settings(database_url=unmigrated_database_url))

    assert "startup jobs not enqueued" in caplog.text
