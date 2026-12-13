"""The always-on worker: claims jobs from the `jobs` table and runs their handlers."""

import logging
import signal
import threading
import traceback
from collections.abc import Iterator, Mapping
from contextlib import contextmanager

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


@contextmanager
def _renewing_lock(
    lock_conn: Connection, job: Jobs, interval_seconds: float, liveness: Liveness | None
) -> Iterator[None]:
    done = threading.Event()

    def renew_until_done() -> None:
        while not done.wait(interval_seconds):
            try:
                if not renew(lock_conn, job):
                    log.warning("job %s (%s) lost its claim while running", job.id, job.kind)
                    return
            except psycopg.Error:
                log.exception("job %s (%s) lock renewal failed", job.id, job.kind)
                continue
            if liveness is not None:
                liveness.beat()

    renewer = threading.Thread(target=renew_until_done, name=f"renew-{job.id}", daemon=True)
    renewer.start()
    try:
        yield
    finally:
        done.set()
        renewer.join()


def _record_failure(conn: Connection, job: Jobs, error: str, *, retry: bool) -> None:
    try:
        fail(conn, job, error, retry=retry)
    except psycopg.Error:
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
    """
    job = claim(conn)
    if job is None:
        return False
    handler = handlers.get(job.kind)
    if handler is None:
        log.error("job %s has unknown kind %r", job.id, job.kind)
        _record_failure(conn, job, f"unknown job kind {job.kind!r}", retry=False)
        return True
    log.info("job %s (%s) attempt %d started", job.id, job.kind, job.attempts)
    try:
        with _renewing_lock(lock_conn, job, heartbeat_seconds, liveness):
            handler(conn, job)
    except Exception as error:
        log.exception("job %s (%s) attempt %d failed", job.id, job.kind, job.attempts)
        _record_failure(conn, job, traceback.format_exc(), retry=not isinstance(error, PermanentJobError))
    else:
        if complete(conn, job):
            log.info("job %s (%s) done", job.id, job.kind)
        else:
            log.warning("job %s (%s) finished after its claim was lost", job.id, job.kind)
    return True


def run(
    settings: Settings,
    stop: threading.Event,
    handlers: Mapping[str, Handler] = HANDLERS,
    liveness: Liveness | None = None,
) -> None:
    """Run jobs until `stop` is set, backing off and reconnecting after any database error.

    Args:
        settings: Pipeline settings.
        stop: Set to finish the current job and return.
        handlers: Handlers keyed by job kind.
        liveness: Beaten after every poll and lock renewal.
    """
    while not stop.is_set():
        try:
            with (
                psycopg.connect(settings.database_url, autocommit=True) as conn,
                psycopg.connect(settings.database_url, autocommit=True) as lock_conn,
            ):
                while not stop.is_set():
                    ran = run_once(conn, lock_conn, handlers, liveness=liveness)
                    if liveness is not None:
                        liveness.beat()
                    if not ran:
                        stop.wait(POLL_INTERVAL_SECONDS)
        except psycopg.Error:
            log.exception("database error; retrying in %.0f s", RECONNECT_DELAY_SECONDS)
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
