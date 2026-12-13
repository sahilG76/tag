"""Job handlers, keyed by job kind."""

import logging
from collections.abc import Callable, Mapping

from psycopg import Connection

from tag_pipeline.schema import Jobs

log = logging.getLogger(__name__)

Handler = Callable[[Connection, Jobs], None]


def heartbeat(conn: Connection, job: Jobs) -> None:
    """Log the job. Proves the cron, the queue and the worker are connected.

    Args:
        conn: Database connection.
        job: The claimed job.
    """
    log.info("heartbeat job %s ran (payload %s)", job.id, job.payload)


HANDLERS: Mapping[str, Handler] = {
    "heartbeat": heartbeat,
}
