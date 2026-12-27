"""The always-on worker: claims jobs from the `jobs` table and runs their handlers."""

import logging
import os
import signal
import threading
import traceback
from collections.abc import Callable, Iterator, Mapping, Sequence
from contextlib import contextmanager
from datetime import timedelta
from functools import partial
from uuid import UUID

import psycopg
from psycopg import Connection

from tag_pipeline import production, refresh
from tag_pipeline.config import Settings
from tag_pipeline.handlers import FIRST_KINDS, HANDLERS, Handler
from tag_pipeline.jobs import (
    HEARTBEAT_INTERVAL,
    PermanentJobError,
    claim,
    complete,
    enqueue_unless_pending,
    fail,
    renew,
)
from tag_pipeline.liveness import Liveness
from tag_pipeline.schema import Jobs
from tag_pipeline.server import InternalServer

log = logging.getLogger(__name__)

POLL_INTERVAL_SECONDS = 1.0
RECONNECT_DELAY_SECONDS = 5.0
LIVENESS_MAX_AGE_SECONDS = 4 * HEARTBEAT_INTERVAL.total_seconds()
WATCHDOG_INTERVAL_SECONDS = 10.0
CONNECT_TIMEOUT = timedelta(seconds=10)
STATEMENT_TIMEOUT = timedelta(minutes=5)
KEEPALIVES_IDLE = timedelta(seconds=30)
KEEPALIVES_INTERVAL = timedelta(seconds=10)
KEEPALIVES_COUNT = 3

Outcome = Callable[[Connection], None]


class ConnectionLost(Exception):
    """A connection broke, or lock renewal failed, while a job ran or its result was being recorded.

    `run` rebuilds both connections, then records `outcome` on the new one.

    Attributes:
        job: The job whose result is not recorded yet.
        outcome: Records the job's result (done, or its failure) on a healthy connection.
    """

    def __init__(self, job: Jobs, outcome: Outcome) -> None:
        super().__init__(f"connection lost while job {job.id} ({job.kind}) ran")
        self.job = job
        self.outcome = outcome


class _Renewer:
    def __init__(self) -> None:
        self.failed = False


@contextmanager
def _renewing_lock(
    lock_conn: Connection, job: Jobs, interval_seconds: float, liveness: Liveness | None
) -> Iterator[_Renewer]:
    done = threading.Event()
    state = _Renewer()

    def renew_until_done() -> None:
        while not done.wait(interval_seconds):
            try:
                claimed = renew(lock_conn, job)
            except psycopg.Error:
                log.exception("job %s (%s) lock renewal failed", job.id, job.kind)
                state.failed = True
                return
            if not claimed:
                log.warning("job %s (%s) lost its claim while running", job.id, job.kind)
                return
            if liveness is not None:
                liveness.beat()

    renewer = threading.Thread(target=renew_until_done, name=f"renew-{job.id}", daemon=True)
    renewer.start()
    try:
        yield state
    finally:
        done.set()
        renewer.join()


def connect(database_url: str) -> Connection:
    """Open an autocommit connection that cannot hang the worker.

    Connecting times out after `CONNECT_TIMEOUT`, TCP keepalives detect a dead peer within about a
    minute, and each statement is cancelled after `STATEMENT_TIMEOUT`.

    Args:
        database_url: Postgres connection URL.

    Returns:
        The open connection.
    """
    return psycopg.connect(
        database_url,
        autocommit=True,
        connect_timeout=int(CONNECT_TIMEOUT.total_seconds()),
        keepalives=1,
        keepalives_idle=int(KEEPALIVES_IDLE.total_seconds()),
        keepalives_interval=int(KEEPALIVES_INTERVAL.total_seconds()),
        keepalives_count=KEEPALIVES_COUNT,
        options=f"-c statement_timeout={int(STATEMENT_TIMEOUT.total_seconds() * 1000)}",
    )


def _is_unusable(conn: Connection) -> bool:
    return conn.closed or conn.broken


def _record(job: Jobs, outcome: Outcome, conn: Connection) -> None:
    try:
        outcome(conn)
    except psycopg.Error as error:
        if _is_unusable(conn):
            raise ConnectionLost(job, outcome) from error
        raise


def _record_done(job: Jobs, conn: Connection) -> None:
    if complete(conn, job):
        log.info("job %s (%s) done", job.id, job.kind)
    else:
        log.warning("job %s (%s) finished after its claim was lost", job.id, job.kind)


def _record_failure(job: Jobs, error: str, retry: bool, conn: Connection) -> None:
    try:
        fail(conn, job, error, retry=retry)
    except psycopg.Error:
        if _is_unusable(conn):
            raise
        log.exception("job %s (%s) failure could not be recorded; error was:\n%s", job.id, job.kind, error)


def run_once(
    conn: Connection,
    lock_conn: Connection,
    handlers: Mapping[str, Handler] = HANDLERS,
    heartbeat_seconds: float = HEARTBEAT_INTERVAL.total_seconds(),
    liveness: Liveness | None = None,
    first_kinds: Sequence[str] = FIRST_KINDS,
    only_kinds: Sequence[str] | None = None,
) -> bool:
    """Claim one job and run it, recording the outcome.

    While the handler runs, a thread renews the job's lock on `lock_conn` every `heartbeat_seconds`,
    so a long job is not reclaimed as stale.

    Args:
        conn: Database connection in autocommit mode, also passed to the handler.
        lock_conn: A second autocommit connection, used only to renew the lock.
        handlers: Handlers keyed by job kind.
        heartbeat_seconds: Seconds between lock renewals.
        liveness: Beaten on each lock renewal.
        first_kinds: Job kinds claimed ahead of every other kind.
        only_kinds: The only job kinds to claim; every kind when None.

    Returns:
        True if a job was claimed, False if none was runnable.

    Raises:
        ConnectionLost: After the job, either connection is closed or broken, or renewal failed.
            The job's outcome is not yet recorded.
    """
    job = claim(conn, first_kinds=first_kinds, only_kinds=only_kinds)
    if job is None:
        return False
    handler = handlers.get(job.kind)
    if handler is None:
        log.warning("job %s has unknown kind %r; released for a newer worker", job.id, job.kind)
        _record_failure(job, f"unknown job kind {job.kind!r}", True, conn)
        return True
    log.info("job %s (%s) attempt %d started", job.id, job.kind, job.attempts)
    outcome: Outcome
    with _renewing_lock(lock_conn, job, heartbeat_seconds, liveness) as renewer:
        try:
            handler(conn, job)
        except Exception as error:
            log.exception("job %s (%s) attempt %d failed", job.id, job.kind, job.attempts)
            outcome = partial(_record_failure, job, traceback.format_exc(), not isinstance(error, PermanentJobError))
        else:
            outcome = partial(_record_done, job)
    if renewer.failed or _is_unusable(conn) or _is_unusable(lock_conn):
        raise ConnectionLost(job, outcome)
    _record(job, outcome, conn)
    return True


def _record_before_exit(settings: Settings, lost: ConnectionLost) -> None:
    try:
        with connect(settings.database_url) as conn:
            lost.outcome(conn)
        log.info("job %s (%s) result recorded before exit", lost.job.id, lost.job.kind)
    except Exception:
        log.exception(
            "job %s (%s) result could not be recorded before exit; it will be reclaimed once stale",
            lost.job.id,
            lost.job.kind,
        )


def run(
    settings: Settings,
    stop: threading.Event,
    handlers: Mapping[str, Handler] = HANDLERS,
    liveness: Liveness | None = None,
    only_kinds: Sequence[str] | None = None,
) -> None:
    """Run jobs until `stop` is set, rebuilding both connections after any error.

    A job interrupted by a lost connection has its result recorded once the new connections are up,
    or, if `stop` is set first, once on a fresh connection before returning.

    Args:
        settings: Pipeline settings.
        stop: Set to finish the current job and return.
        handlers: Handlers keyed by job kind.
        liveness: Beaten after every poll, lock renewal and error backoff.
        only_kinds: The only job kinds to claim; every kind when None.
    """
    pending: ConnectionLost | None = None
    while not stop.is_set():
        try:
            with connect(settings.database_url) as conn, connect(settings.database_url) as lock_conn:
                if pending is not None:
                    _record(pending.job, pending.outcome, conn)
                    pending = None
                while not stop.is_set():
                    ran = run_once(conn, lock_conn, handlers, liveness=liveness, only_kinds=only_kinds)
                    if liveness is not None:
                        liveness.beat()
                    if not ran:
                        stop.wait(POLL_INTERVAL_SECONDS)
        except ConnectionLost as lost:
            log.warning("%s; reconnecting to record its result", lost)
            pending = lost
        except Exception:
            log.exception("worker loop error; retrying in %.0f s", RECONNECT_DELAY_SECONDS)
            stop.wait(RECONNECT_DELAY_SECONDS)
            if liveness is not None:
                liveness.beat()
    if pending is not None:
        _record_before_exit(settings, pending)


def run_lanes(
    settings: Settings,
    stop: threading.Event,
    handlers: Mapping[str, Handler] = HANDLERS,
    livenesses: tuple[Liveness, Liveness] | None = None,
) -> None:
    """Run the main loop and a loop that claims only `FIRST_KINDS`, each on its own connections, until `stop` is set.

    The main loop takes every kind, `FIRST_KINDS` first. The second loop runs those kinds while the main
    loop is busy with a long catalog job, so a person never waits behind a batch.

    Args:
        settings: Pipeline settings.
        stop: Set to finish both loops' current jobs and return.
        handlers: Handlers keyed by job kind.
        livenesses: The main loop's and the `FIRST_KINDS` loop's liveness, or None for neither.
    """
    main_liveness, first_liveness = livenesses or (None, None)
    first_lane = threading.Thread(
        target=run,
        args=(settings, stop, handlers, first_liveness, FIRST_KINDS),
        name="first-kinds",
        daemon=True,
    )
    first_lane.start()
    try:
        run(settings, stop, handlers, main_liveness)
    finally:
        stop.set()
        first_lane.join()


def watch(
    liveness: Liveness,
    stop: threading.Event,
    exit_process: Callable[[int], object] = os._exit,
    interval_seconds: float = WATCHDOG_INTERVAL_SECONDS,
) -> None:
    """Exit the process once `liveness` goes stale, so Railway restarts the worker.

    Args:
        liveness: The run loop's liveness.
        stop: Set to stop watching.
        exit_process: Called with exit code 1 when liveness is stale.
        interval_seconds: Seconds between checks.
    """
    while not stop.wait(interval_seconds):
        if not liveness.is_fresh():
            log.critical(
                "worker loop made no progress for %.0f s (limit %.0f s); exiting",
                liveness.age_seconds(),
                liveness.max_age_seconds,
            )
            exit_process(1)
            return


STARTUP_JOBS = ("sync_labels",)


def enqueue_startup_jobs(settings: Settings, kinds: tuple[str, ...] = STARTUP_JOBS) -> None:
    """Enqueue the jobs every deploy runs, unless one of each is already pending.

    A database that cannot be reached or is not migrated yet is logged and skipped, so the worker still starts.

    Args:
        settings: Pipeline settings.
        kinds: Job kinds to enqueue.
    """
    try:
        with connect(settings.database_url) as conn:
            for kind in kinds:
                job_id = enqueue_unless_pending(conn, kind)
                log.info("startup job %s %s", kind, "already pending" if job_id is None else f"enqueued as {job_id}")
    except psycopg.Error:
        log.exception("startup jobs not enqueued")


def refresher(settings: Settings) -> Callable[[UUID], refresh.Refresh]:
    """Refresh products for the internal server's request threads, holding no connection during the store request.

    Each refresh reads its target on one short connection, waits on the store's throttle and fetches with none
    open, then writes on another.

    Args:
        settings: Pipeline settings.

    Returns:
        A function that refreshes one product and says what it did. Outside production it skips every product.
    """

    def refresh_one(product_id: UUID) -> refresh.Refresh:
        if production.skips(refresh.JOB_KIND):
            return refresh.Refresh.SKIPPED
        with connect(settings.database_url) as conn:
            target = refresh.load(conn, product_id)
        if target is None:
            return refresh.Refresh.SKIPPED
        answer = refresh.fetch(target)
        with connect(settings.database_url) as conn:
            return refresh.store(conn, target, answer)

    return refresh_one


def main() -> None:
    """Entry point for `pipeline-worker`: serve the internal HTTP endpoints and run jobs until SIGTERM."""
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    settings = Settings.from_env()
    stop = threading.Event()
    for signum in (signal.SIGTERM, signal.SIGINT):
        signal.signal(signum, lambda *_: stop.set())
    liveness = Liveness(LIVENESS_MAX_AGE_SECONDS)
    first_liveness = Liveness(LIVENESS_MAX_AGE_SECONDS)
    server = InternalServer(settings.port, (liveness, first_liveness), refresher(settings))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    log.info("worker started; internal server on port %d", server.port)
    enqueue_startup_jobs(settings)
    for name, lane_liveness in (("watchdog", liveness), ("watchdog-first-kinds", first_liveness)):
        lane_liveness.beat()
        threading.Thread(target=watch, args=(lane_liveness, stop), name=name, daemon=True).start()
    try:
        run_lanes(settings, stop, livenesses=(liveness, first_liveness))
    finally:
        server.shutdown()
        server.server_close()
        log.info("worker stopped")
