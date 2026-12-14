"""Job handlers, keyed by job kind."""

import logging
from collections.abc import Callable, Mapping

from psycopg import Connection

from tag_pipeline import labels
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


def sync_labels(conn: Connection, job: Jobs) -> None:
    """Write `labels.yaml` to `labels` and `onboarding_labels`.

    Args:
        conn: Database connection.
        job: The claimed job.
    """
    report = labels.sync(conn, labels.load())
    log.info(
        "labels synced: %d inserted, %d updated, %d in onboarding",
        report.inserted,
        report.updated,
        report.onboarding,
    )


HANDLERS: Mapping[str, Handler] = {
    "heartbeat": heartbeat,
    "sync_labels": sync_labels,
}
