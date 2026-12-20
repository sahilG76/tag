"""Job handlers, keyed by job kind."""

import logging
from collections.abc import Callable, Mapping
from uuid import UUID

from psycopg import Connection

from tag_pipeline import images, importer, labeling, labels
from tag_pipeline.admin.sources import IMPORT_JOB_KIND
from tag_pipeline.jobs import PermanentJobError, enqueue
from tag_pipeline.schema import Jobs
from tag_pipeline.storage import BucketSettings, S3Store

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


def import_source(conn: Connection, job: Jobs) -> None:
    """Import the source named by the payload's `source_id`, unless it is paused when the job runs.

    Args:
        conn: Database connection.
        job: The claimed job.

    Raises:
        PermanentJobError: The payload has no valid `source_id`, or the source can't be imported.
    """
    payload = job.payload if isinstance(job.payload, dict) else {}
    try:
        source_id = UUID(str(payload["source_id"]))
    except (KeyError, ValueError) as error:
        raise PermanentJobError(f"payload has no valid source_id: {job.payload!r}") from error
    importer.import_source(conn, source_id)


def label_products(conn: Connection, job: Jobs) -> None:
    """Send the products that need labels as one batch, within the daily cap.

    Skipped, with a warning, while `ANTHROPIC_API_KEY` is not set.

    Args:
        conn: Database connection.
        job: The claimed job.
    """
    client = labeling.client_from_env()
    if client is None:
        log.warning("ANTHROPIC_API_KEY is not set; labeling skipped")
        return
    labeling.submit_batch(conn, client)


def poll_label_batch(conn: Connection, job: Jobs) -> None:
    """Collect the label batch named by the payload's `label_batch_id`, or poll it again later.

    Args:
        conn: Database connection.
        job: The claimed job.

    Raises:
        PermanentJobError: The payload has no valid `label_batch_id`.
        RuntimeError: `ANTHROPIC_API_KEY` is not set, so the batch can't be read; the job retries.
    """
    payload = job.payload if isinstance(job.payload, dict) else {}
    try:
        label_batch_id = UUID(str(payload["label_batch_id"]))
    except (KeyError, ValueError) as error:
        raise PermanentJobError(f"payload has no valid label_batch_id: {job.payload!r}") from error
    client = labeling.client_from_env()
    if client is None:
        raise RuntimeError("ANTHROPIC_API_KEY is not set; can't read label batch results")
    labeling.collect_batch(conn, client, label_batch_id)


def copy_images(conn: Connection, job: Jobs) -> None:
    """Copy the images of one batch of products that need it, then enqueue the next batch if there may be more.

    Args:
        conn: Database connection.
        job: The claimed job. Its payload's optional `has_image` and `before` are the `images.CopyCursor` to
            continue from. Any other payload starts from the top.

    Raises:
        PermanentJobError: The payload has a `before` that is not a UUID.
    """
    payload = job.payload if isinstance(job.payload, dict) else {}
    try:
        cursor = (
            images.CopyCursor(has_image=payload.get("has_image") is True, before=UUID(str(payload["before"])))
            if payload.get("before")
            else None
        )
    except ValueError as error:
        raise PermanentJobError(f"payload has an invalid before: {job.payload!r}") from error
    report = images.copy_batch(conn, S3Store(BucketSettings.from_env()), cursor)
    log.info(
        "images: %d products copied, %d failed, %d deferred to the next run",
        report.copied,
        report.failed,
        report.deferred,
    )
    if report.next is not None:
        enqueue(conn, images.COPY_JOB_KIND, {"has_image": report.next.has_image, "before": str(report.next.before)})


def prune_images(conn: Connection, job: Jobs) -> None:
    """Delete images no product has used for 90 days.

    Args:
        conn: Database connection.
        job: The claimed job.
    """
    deleted = images.prune(conn, S3Store(BucketSettings.from_env()))
    log.info("images: %d unused images deleted", deleted)


HANDLERS: Mapping[str, Handler] = {
    "heartbeat": heartbeat,
    "sync_labels": sync_labels,
    IMPORT_JOB_KIND: import_source,
    labeling.LABEL_JOB_KIND: label_products,
    labeling.POLL_JOB_KIND: poll_label_batch,
    images.COPY_JOB_KIND: copy_images,
    images.PRUNE_JOB_KIND: prune_images,
}
