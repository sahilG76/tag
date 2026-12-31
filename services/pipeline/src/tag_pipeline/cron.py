"""The `pipeline-cron` entry point: enqueues the jobs due today, then exits."""

import logging
from collections.abc import Iterable
from dataclasses import dataclass
from datetime import UTC, date, datetime
from uuid import UUID

import psycopg
from psycopg import Connection

from tag_pipeline import backups, catalog_copy, catalog_load, hidden_images, production, store_cap
from tag_pipeline.admin import sources
from tag_pipeline.config import Settings
from tag_pipeline.images import COPY_JOB_KIND, PRUNE_JOB_KIND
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


SCHEDULES: tuple[Schedule, ...] = (
    Schedule("heartbeat"),
    Schedule(backups.JOB_KIND),
    Schedule(PRUNE_JOB_KIND),
)
AFTER_IMPORTS: tuple[Schedule, ...] = (
    Schedule(store_cap.JOB_KIND),
    Schedule(COPY_JOB_KIND),
    Schedule(hidden_images.JOB_KIND),
    Schedule(LABEL_JOB_KIND),
    Schedule(catalog_copy.JOB_KIND),
)
OUTSIDE_PRODUCTION: tuple[Schedule, ...] = (Schedule("heartbeat"), Schedule(catalog_load.JOB_KIND))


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
    """Enqueue an import of every active, shown Shopify source that has none queued or running.

    Args:
        conn: Database connection in autocommit mode.

    Returns:
        Ids of the jobs enqueued.
    """
    enqueued: list[UUID] = []
    rows = conn.execute(
        "select id, name from sources where status = 'active' and hidden_at is null and kind = 'shopify' order by id"
    )
    for source_id, name in rows.fetchall():
        try:
            job_id = sources.import_now(conn, source_id)
        except sources.SourceNotFoundError, sources.SourcePausedError, sources.SourceHiddenError:
            log.info("source %s (%s) was removed, paused or hidden; import skipped", source_id, name)
            continue
        if job_id is None:
            log.info("import of %s (%s) already pending; skipped", source_id, name)
            continue
        log.info("enqueued import of %s (%s): job %s", source_id, name, job_id)
        enqueued.append(job_id)
    return enqueued


def enqueue_today(conn: Connection, today: date) -> list[UUID]:
    """Enqueue everything due: in production every schedule and import, elsewhere only `OUTSIDE_PRODUCTION`.

    Args:
        conn: Database connection in autocommit mode.
        today: The day of the run, in UTC.

    Returns:
        Ids of the jobs enqueued.
    """
    if production.skips("the nightly import, photos, labeling, catalog copy and backup"):
        return enqueue_due(conn, today, OUTSIDE_PRODUCTION)
    return enqueue_due(conn, today) + enqueue_imports(conn) + enqueue_due(conn, today, AFTER_IMPORTS)


def main() -> None:
    """Entry point for `pipeline-cron`: enqueue today's jobs and exit.

    Raises:
        SystemExit: With code 1 when `PRODUCTION_ENVIRONMENT_ID` is missing on Railway, so the run shows as failed.
    """
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    settings = Settings.from_env()
    with psycopg.connect(settings.database_url, autocommit=True) as conn:
        enqueued = enqueue_today(conn, datetime.now(UTC).date())
    log.info("cron enqueued %d job(s)", len(enqueued))
    if production.is_misconfigured():
        raise SystemExit(1)
