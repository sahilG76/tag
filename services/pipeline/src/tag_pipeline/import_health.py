"""What the admin app's Import health page reads: runs in `import_runs` and `import_source` job errors."""

import re
from dataclasses import dataclass
from datetime import datetime
from typing import Literal
from uuid import UUID

from psycopg import Connection
from psycopg.rows import class_row

from tag_pipeline.admin.sources import IMPORT_JOB_KIND
from tag_pipeline.schema import ImportRuns

_EXCEPTION_LINE = re.compile(r"^[\w.]*(Error|Exception)\b")


@dataclass(frozen=True)
class JobError:
    """An `import_source` job that has an error: failed for good, or waiting to retry.

    Attributes:
        job_id: The job.
        source_id: The source the job imports.
        status: `failed` when it is out of attempts or can't be retried, `queued` while it waits to retry.
        attempts: Attempts made so far.
        created_at: When the job was queued.
        error: The stored error, usually a traceback.
    """

    job_id: UUID
    source_id: UUID
    status: Literal["queued", "running", "failed"]
    attempts: int
    created_at: datetime
    error: str

    @property
    def summary(self) -> str:
        """The error's last exception line, such as `httpx.HTTPStatusError: …`, else its last non-blank line."""
        lines = [line.strip() for line in self.error.splitlines() if line.strip()]
        exceptions = [line for line in lines if _EXCEPTION_LINE.match(line)]
        return (exceptions or lines or [""])[-1]


def failed_validation(run: ImportRuns) -> tuple[int, float]:
    """Products of a run that can't be listed: stored unlisted, or dropped for having no id.

    This share is the "products render consistently" success metric.

    Args:
        run: The run.

    Returns:
        The count, and its share of every product in the feed (0 to 1).
    """
    failed = run.invalid + run.dropped
    total = run.seen + run.dropped
    return failed, failed / total if total else 0.0


@dataclass(frozen=True)
class ProductCounts:
    """How many of a source's stored products are shown.

    Attributes:
        shown: Listed products.
        hidden: Products over the store cap or failing validation.
        labeled: Shown products that have labels.
    """

    shown: int
    hidden: int
    labeled: int


def product_counts(conn: Connection) -> dict[UUID, ProductCounts]:
    """Count each source's shown, hidden and labeled products.

    Args:
        conn: Database connection.

    Returns:
        Counts by source id. Sources without products are missing.
    """
    rows = conn.execute(
        """
        select p.source_id, count(*) filter (where p.listed and s.hidden_at is null),
               count(*) filter (where not p.listed or s.hidden_at is not null),
               count(*) filter (where p.listed and s.hidden_at is null and p.label_version is not null)
        from products p join sources s on s.id = p.source_id group by p.source_id
        """
    ).fetchall()
    return {source_id: ProductCounts(shown, hidden, labeled) for source_id, shown, hidden, labeled in rows}


def recent_runs(conn: Connection, per_source: int) -> dict[UUID, list[ImportRuns]]:
    """Find each source's latest runs.

    Args:
        conn: Database connection.
        per_source: How many runs to return for each source.

    Returns:
        Runs by source id, newest first. Sources that never ran are missing.
    """
    with conn.cursor(row_factory=class_row(ImportRuns)) as cur:
        rows = cur.execute(
            """
            select id, source_id, started_at, finished_at, seen, dropped, inserted, changed, invalid, unavailable
            from (
              select *, row_number() over (partition by source_id order by finished_at desc) as n from import_runs
            ) ranked
            where n <= %s
            order by source_id, finished_at desc
            """,
            (per_source,),
        ).fetchall()
    runs: dict[UUID, list[ImportRuns]] = {}
    for run in rows:
        runs.setdefault(run.source_id, []).append(run)
    return runs


def recent_errors(conn: Connection, per_source: int) -> dict[UUID, list[JobError]]:
    """Find each source's latest `import_source` jobs that have an error since its latest successful run.

    A job that later succeeds has its error cleared, so these are the failed jobs and those waiting to retry.
    Jobs queued before the source's latest run in `import_runs` finished are left out: the source has
    recovered since.

    Args:
        conn: Database connection.
        per_source: How many jobs to return for each source.

    Returns:
        Jobs by source id, newest first. Sources without errors are missing.
    """
    rows = conn.execute(
        """
        select id, source_id, status, attempts, created_at, error
        from (
          select j.*, s.id as source_id,
                 row_number() over (partition by s.id order by j.created_at desc, j.id desc) as n
          from jobs j
          join sources s on s.id::text = j.payload ->> 'source_id'
          where j.kind = %s and j.error is not null
            and j.created_at > coalesce(
              (select max(r.finished_at) from import_runs r where r.source_id = s.id), '-infinity'
            )
        ) ranked
        where n <= %s
        order by source_id, created_at desc, id desc
        """,
        (IMPORT_JOB_KIND, per_source),
    ).fetchall()
    errors: dict[UUID, list[JobError]] = {}
    for job_id, source_id, status, attempts, created_at, error in rows:
        errors.setdefault(source_id, []).append(
            JobError(
                job_id=job_id,
                source_id=source_id,
                status=status,
                attempts=attempts,
                created_at=created_at,
                error=error,
            )
        )
    return errors
