"""The `pipeline-cron` entry point: enqueues the jobs due today, then exits."""

import logging
from collections.abc import Iterable
from dataclasses import dataclass
from datetime import UTC, date, datetime
from uuid import UUID

import psycopg
from psycopg import Connection

from tag_pipeline.config import Settings
from tag_pipeline.jobs import enqueue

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
        with conn.transaction():
            conn.execute("select pg_advisory_xact_lock(hashtext(%s))", (f"cron:{schedule.kind}",))
            pending = conn.execute(
                "select exists (select 1 from jobs where kind = %s and status in ('queued', 'running'))",
                (schedule.kind,),
            ).fetchone()
            if pending and pending[0]:
                log.info("%s already pending; skipped", schedule.kind)
                continue
            job_id = enqueue(conn, schedule.kind)
        log.info("enqueued %s job %s", schedule.kind, job_id)
        enqueued.append(job_id)
    return enqueued


def main() -> None:
    """Entry point for `pipeline-cron`: enqueue today's jobs and exit."""
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    settings = Settings.from_env()
    with psycopg.connect(settings.database_url, autocommit=True) as conn:
        enqueued = enqueue_due(conn, datetime.now(UTC).date())
    log.info("cron enqueued %d job(s)", len(enqueued))
