"""The always-on worker: claims jobs from the `jobs` table and runs their handlers."""

import logging
import signal
import threading
import traceback
from collections.abc import Mapping

import psycopg
from psycopg import Connection

from tag_pipeline.config import Settings
from tag_pipeline.handlers import HANDLERS, Handler
from tag_pipeline.jobs import PermanentJobError, claim, complete, fail
from tag_pipeline.server import InternalServer

log = logging.getLogger(__name__)

POLL_INTERVAL_SECONDS = 1.0
RECONNECT_DELAY_SECONDS = 5.0


def run_once(conn: Connection, handlers: Mapping[str, Handler] = HANDLERS) -> bool:
    """Claim one job and run it, recording the outcome.

    Args:
        conn: Database connection in autocommit mode.
        handlers: Handlers keyed by job kind.

    Returns:
        True if a job was claimed, False if none was runnable.
    """
    job = claim(conn)
    if job is None:
        return False
    handler = handlers.get(job.kind)
    if handler is None:
        log.error("job %s has unknown kind %r", job.id, job.kind)
        fail(conn, job, f"unknown job kind {job.kind!r}", retry=False)
        return True
    log.info("job %s (%s) attempt %d started", job.id, job.kind, job.attempts)
    try:
        handler(conn, job)
    except Exception as error:
        log.exception("job %s (%s) attempt %d failed", job.id, job.kind, job.attempts)
        fail(conn, job, traceback.format_exc(), retry=not isinstance(error, PermanentJobError))
    else:
        if complete(conn, job):
            log.info("job %s (%s) done", job.id, job.kind)
        else:
            log.warning("job %s (%s) finished after its claim was lost", job.id, job.kind)
    return True


def run(settings: Settings, stop: threading.Event, handlers: Mapping[str, Handler] = HANDLERS) -> None:
    """Run jobs until `stop` is set, reconnecting when the database connection drops.

    Args:
        settings: Pipeline settings.
        stop: Set to finish the current job and return.
        handlers: Handlers keyed by job kind.
    """
    while not stop.is_set():
        try:
            with psycopg.connect(settings.database_url, autocommit=True) as conn:
                while not stop.is_set():
                    if not run_once(conn, handlers):
                        stop.wait(POLL_INTERVAL_SECONDS)
        except psycopg.OperationalError:
            log.exception("database connection lost; reconnecting")
            stop.wait(RECONNECT_DELAY_SECONDS)


def main() -> None:
    """Entry point for `pipeline-worker`: serve the internal HTTP endpoints and run jobs until SIGTERM."""
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    settings = Settings.from_env()
    stop = threading.Event()
    for signum in (signal.SIGTERM, signal.SIGINT):
        signal.signal(signum, lambda *_: stop.set())
    server = InternalServer(settings.port)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    log.info("worker started; internal server on port %d", server.port)
    try:
        run(settings, stop)
    finally:
        server.shutdown()
        server.server_close()
        log.info("worker stopped")
