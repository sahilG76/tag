"""The `pipeline-cron` entry point: enqueues the jobs due today, then exits."""

import logging
from collections.abc import Iterable
from dataclasses import dataclass
from datetime import UTC, date, datetime
from uuid import UUID

import psycopg
from psycopg import Connection

from tag_pipeline.admin import sources
from tag_pipeline.config import Settings
from tag_pipeline.jobs import enqueue_unless_pending
from tag_pipeline.labeling import LABEL_JOB_KIND

log = logging.getLogger(__name__)

EVERY_DAY = frozenset(range(7))


@dataclass(frozen=True)
class Schedule:
    """A job kind the cron enqueues.

    Attributes:
        kind: Job kind to enqueue.
        weekdays: Days it is due, Monday = 0 (as `date.weekday`).
    """

    kind: str
    weekdays: frozenset[int] = EVERY_DAY


SCHEDULES: tuple[Schedule, ...] = (Schedule("heartbeat"),)


def due(schedules: Iterable[Schedule], today: date) -> list[Schedule]:
    """Schedules due on a given day.

    Args:
        schedules: Schedules to check.
        today: The day of the run, in UTC.

    Returns:
        The schedules whose weekdays include `today`.
    """
    return [schedule for schedule in schedules if today.weekday() in schedule.weekdays]


def enqueue_due(conn: Connection, today: date, schedules: Iterable[Schedule] = SCHEDULES) -> list[UUID]:
    """Enqueue every due job kind that has no job queued or running already.

    Args:
        conn: Database connection in autocommit mode.
        today: The day of the run, in UTC.
        schedules: Schedules to check.

    Returns:
        Ids of the jobs enqueued.
    """
    enqueued: list[UUID] = []
    for schedule in due(schedules, today):
        job_id = enqueue_unless_pending(conn, schedule.kind)
        if job_id is None:
            log.info("%s already pending or being enqueued; skipped", schedule.kind)
            continue
        log.info("enqueued %s job %s", schedule.kind, job_id)
        enqueued.append(job_id)
    return enqueued


def enqueue_imports(conn: Connection) -> list[UUID]:
    """Enqueue an import of every active Shopify source that has none queued or running.

    Args:
        conn: Database connection in autocommit mode.

    Returns:
        Ids of the jobs enqueued.
    """
    enqueued: list[UUID] = []
    rows = conn.execute("select id, name from sources where status = 'active' and kind = 'shopify' order by id")
    for source_id, name in rows.fetchall():
        try:
            job_id = sources.import_now(conn, source_id)
        except sources.SourceNotFoundError, sources.SourcePausedError:
            log.info("source %s (%s) was removed or paused; import skipped", source_id, name)
            continue
        if job_id is None:
            log.info("import of %s (%s) already pending; skipped", source_id, name)
            continue
        log.info("enqueued import of %s (%s): job %s", source_id, name, job_id)
        enqueued.append(job_id)
    return enqueued


def enqueue_labeling(conn: Connection) -> list[UUID]:
    """Enqueue `label_products` unless one is pending. Called after the imports, so it runs after them.

    Args:
        conn: Database connection in autocommit mode.

    Returns:
        The id of the job enqueued, or nothing when one was pending.
    """
    job_id = enqueue_unless_pending(conn, LABEL_JOB_KIND)
    if job_id is None:
        log.info("%s already pending or being enqueued; skipped", LABEL_JOB_KIND)
        return []
    log.info("enqueued %s job %s", LABEL_JOB_KIND, job_id)
    return [job_id]


def enqueue_all(conn: Connection, today: date) -> list[UUID]:
    """Enqueue today's scheduled jobs, then every import, then labeling, so labeling is claimed last.

    Args:
        conn: Database connection in autocommit mode.
        today: The day of the run, in UTC.

    Returns:
        Ids of the jobs enqueued, in order.
    """
    return enqueue_due(conn, today) + enqueue_imports(conn) + enqueue_labeling(conn)


def main() -> None:
    """Entry point for `pipeline-cron`: enqueue today's jobs and exit."""
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    settings = Settings.from_env()
    with psycopg.connect(settings.database_url, autocommit=True) as conn:
        enqueued = enqueue_all(conn, datetime.now(UTC).date())
    log.info("cron enqueued %d job(s)", len(enqueued))
