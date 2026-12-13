"""The always-on worker: claims jobs from the `jobs` table and runs their handlers."""

import logging
import signal
import threading
import traceback
from collections.abc import Callable, Iterator, Mapping
from contextlib import contextmanager
from functools import partial

import psycopg
from psycopg import Connection

from tag_pipeline.config import Settings
from tag_pipeline.handlers import HANDLERS, Handler
from tag_pipeline.jobs import HEARTBEAT_INTERVAL, PermanentJobError, claim, complete, fail, renew
from tag_pipeline.liveness import Liveness
from tag_pipeline.schema import Jobs
from tag_pipeline.server import InternalServer

log = logging.getLogger(__name__)

POLL_INTERVAL_SECONDS = 1.0
RECONNECT_DELAY_SECONDS = 5.0
LIVENESS_MAX_AGE_SECONDS = 4 * HEARTBEAT_INTERVAL.total_seconds()

Outcome = Callable[[Connection], None]


class ConnectionLost(Exception):
    """A connection broke, or lock renewal failed, while a job ran.

    `run` rebuilds both connections, then records `outcome` on the new one.

    Attributes:
        outcome: Records the job's result (done, or its failure) on a healthy connection.
    """

    def __init__(self, job: Jobs, outcome: Outcome) -> None:
        super().__init__(f"connection lost while job {job.id} ({job.kind}) ran")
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


def _is_unusable(conn: Connection) -> bool:
    return conn.closed or conn.broken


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

    Returns:
        True if a job was claimed, False if none was runnable.

    Raises:
        ConnectionLost: After the job, either connection is closed or broken, or renewal failed.
            The job's outcome is not yet recorded.
    """
    job = claim(conn)
    if job is None:
        return False
    handler = handlers.get(job.kind)
    if handler is None:
        log.error("job %s has unknown kind %r", job.id, job.kind)
        _record_failure(job, f"unknown job kind {job.kind!r}", False, conn)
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
    outcome(conn)
    return True


def run(
    settings: Settings,
    stop: threading.Event,
    handlers: Mapping[str, Handler] = HANDLERS,
    liveness: Liveness | None = None,
) -> None:
    """Run jobs until `stop` is set, rebuilding both connections after any error.

    A job interrupted by a lost connection has its outcome recorded once the new connections are up.

    Args:
        settings: Pipeline settings.
        stop: Set to finish the current job and return.
        handlers: Handlers keyed by job kind.
        liveness: Beaten after every poll and lock renewal.
    """
    pending: Outcome | None = None
    while not stop.is_set():
        try:
            with (
                psycopg.connect(settings.database_url, autocommit=True) as conn,
                psycopg.connect(settings.database_url, autocommit=True) as lock_conn,
            ):
                if pending is not None:
                    pending(conn)
                    pending = None
                while not stop.is_set():
                    ran = run_once(conn, lock_conn, handlers, liveness=liveness)
                    if liveness is not None:
                        liveness.beat()
                    if not ran:
                        stop.wait(POLL_INTERVAL_SECONDS)
        except ConnectionLost as lost:
            log.warning("%s; reconnecting to record its outcome", lost)
            pending = lost.outcome
        except Exception:
            log.exception("worker loop error; retrying in %.0f s", RECONNECT_DELAY_SECONDS)
            stop.wait(RECONNECT_DELAY_SECONDS)


def main() -> None:
    """Entry point for `pipeline-worker`: serve the internal HTTP endpoints and run jobs until SIGTERM."""
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    settings = Settings.from_env()
    stop = threading.Event()
    for signum in (signal.SIGTERM, signal.SIGINT):
        signal.signal(signum, lambda *_: stop.set())
    liveness = Liveness(LIVENESS_MAX_AGE_SECONDS)
    server = InternalServer(settings.port, liveness)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    log.info("worker started; internal server on port %d", server.port)
    try:
        run(settings, stop, liveness=liveness)
    finally:
        server.shutdown()
        server.server_close()
        log.info("worker stopped")
