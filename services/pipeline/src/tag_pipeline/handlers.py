"""Job handlers, keyed by job kind."""

import logging
from collections.abc import Callable, Mapping
from datetime import UTC, datetime
from functools import wraps
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import UUID

import httpx
from psycopg import Connection
from pydantic import TypeAdapter, ValidationError

from tag_pipeline import (
    backups,
    catalog_copy,
    catalog_load,
    hidden_images,
    images,
    importer,
    labeling,
    labels,
    production,
    profile_photos,
    refresh,
    store_cap,
)
from tag_pipeline.admin.sources import IMPORT_JOB_KIND
from tag_pipeline.config import MissingSettingError
from tag_pipeline.jobs import PermanentJobError, enqueue
from tag_pipeline.schema import Jobs
from tag_pipeline.storage import BucketSettings, S3Store
from tag_pipeline.store_client import RefusedRequestError

log = logging.getLogger(__name__)

Handler = Callable[[Connection, Jobs], None]


def _production_only(handler: Handler) -> Handler:
    @wraps(handler)
    def run(conn: Connection, job: Jobs) -> None:
        if not production.skips(job.kind):
            handler(conn, job)

    return run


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
    """Import the source named by the payload's `source_id`, unless it is paused or hidden when the job runs.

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


def apply_store_cap(conn: Connection, job: Jobs) -> None:
    """Hide every source's products over the store cap, including sources whose import failed or is paused.

    Args:
        conn: Database connection.
        job: The claimed job.
    """
    log.info("store cap: %d products hidden", store_cap.enforce_all(conn))


def label_products(conn: Connection, job: Jobs) -> None:
    """Send the products that need labels as one batch.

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


_COPY_CURSOR = TypeAdapter(images.CopyCursor)


def copy_images(conn: Connection, job: Jobs) -> None:
    """Copy the images of one batch of products that need it, then enqueue the next batch if there may be more.

    Args:
        conn: Database connection.
        job: The claimed job. A payload with `started_at` is the `images.CopyCursor` to continue from. Any
            other payload starts a new run.

    Raises:
        PermanentJobError: The payload has a `started_at` but isn't a valid cursor.
    """
    payload = job.payload if isinstance(job.payload, dict) else {}
    try:
        cursor = _COPY_CURSOR.validate_python(payload) if "started_at" in payload else None
    except ValidationError as error:
        raise PermanentJobError(f"payload has an invalid cursor: {job.payload!r}") from error
    report = images.copy_batch(conn, S3Store(BucketSettings.from_env()), cursor)
    log.info(
        "images: %d products copied, %d failed, %d deferred to the next run",
        report.copied,
        report.failed,
        report.deferred,
    )
    if report.next is not None:
        enqueue(conn, images.COPY_JOB_KIND, _COPY_CURSOR.dump_python(report.next, mode="json"))


def prune_images(conn: Connection, job: Jobs) -> None:
    """Delete images no product has used for 90 days.

    Args:
        conn: Database connection.
        job: The claimed job.
    """
    deleted = images.prune(conn, S3Store(BucketSettings.from_env()))
    log.info("images: %d unused images deleted", deleted)


def sync_hidden_images(conn: Connection, job: Jobs) -> None:
    """Write the list of hidden brands' photos to the images bucket, for the `img` service.

    Args:
        conn: Database connection in autocommit mode.
        job: The claimed job.
    """
    store = S3Store(BucketSettings.from_env())
    with conn.transaction():
        conn.execute("select pg_advisory_xact_lock(hashtext(%s))", (hidden_images.JOB_KIND,))
        body = hidden_images.build_list(conn)
        store.put(hidden_images.LIST_KEY, body, content_type="text/plain", cache_control="no-store")
    log.info("images: %d photos of hidden brands blocked", len(body.split()))


def resize_profile_photo(conn: Connection, job: Jobs) -> None:
    """Write the square sizes of the profile photo named by the payload's `key`.

    Args:
        conn: Database connection.
        job: The claimed job.

    Raises:
        PermanentJobError: The payload has no valid `key`, or its upload is missing or isn't a readable image.
    """
    payload = job.payload if isinstance(job.payload, dict) else {}
    key = payload.get("key")
    if not isinstance(key, str) or not profile_photos.PHOTO_KEY_PATTERN.fullmatch(key):
        raise PermanentJobError(f"payload has no valid key: {job.payload!r}")
    try:
        profile_photos.process(conn, S3Store(BucketSettings.from_env()), key)
    except images.PermanentImageError as error:
        raise PermanentJobError(str(error)) from error


def refresh_product(conn: Connection, job: Jobs) -> None:
    """Refresh the product named by the payload's `product_id`, unless it was refreshed after the job was queued.

    Args:
        conn: Database connection.
        job: The claimed job.

    Raises:
        PermanentJobError: The payload has no valid `product_id`, the product doesn't exist or can't be
            refreshed, the store answered with a client error or redirected too many times, or
            `store_client` refused the request. A 429 never gets here: it pauses the store and the refresh
            is skipped.
    """
    payload = job.payload if isinstance(job.payload, dict) else {}
    try:
        product_id = UUID(str(payload["product_id"]))
    except (KeyError, ValueError) as error:
        raise PermanentJobError(f"payload has no valid product_id: {job.payload!r}") from error
    try:
        result = refresh.refresh_product(conn, product_id, unless_refreshed_since=job.created_at)
    except (refresh.ProductNotFoundError, refresh.NotRefreshableError) as error:
        raise PermanentJobError(f"product {product_id} can't be refreshed: {error}") from error
    except httpx.HTTPStatusError as error:
        status = error.response.status_code
        if 400 <= status < 500:
            raise PermanentJobError(f"{error.request.url} answered {status}") from error
        raise
    except (RefusedRequestError, httpx.TooManyRedirects) as error:
        raise PermanentJobError(f"product {product_id} can't be refreshed: {error}") from error
    log.info("product %s refresh: %s", product_id, result.value)


_WAITING_SINCE = TypeAdapter(datetime)


def save_catalog_copy(conn: Connection, job: Jobs) -> None:
    """Save the catalog copy that test environments load, once imports, the store cap and photos are done.

    While they aren't, the job queues itself again for `catalog_copy.RECHECK_AFTER` later.

    Args:
        conn: Database connection.
        job: The claimed job. The payload's `waiting_since` is when the copy first became due. `allow_shrink`
            set to true saves a copy that lists fewer than half the products of the last one.

    Raises:
        PermanentJobError: The payload's `waiting_since` isn't a time, a copied table holds personal data, no
            product is listed, or the shown catalog shrank by more than half. The last copy is kept.
    """
    payload = job.payload if isinstance(job.payload, dict) else {}
    try:
        since = _WAITING_SINCE.validate_python(payload.get("waiting_since", job.created_at))
    except ValidationError as error:
        raise PermanentJobError(f"payload has an invalid waiting_since: {job.payload!r}") from error
    if catalog_copy.should_wait(conn, since):
        row = conn.execute("select now() + %s", (catalog_copy.RECHECK_AFTER,)).fetchone()
        assert row is not None
        enqueue(conn, catalog_copy.JOB_KIND, {**payload, "waiting_since": since.isoformat()}, run_after=row[0])
        log.info("catalog copy: imports or photos are still going; checking again at %s", row[0])
        return
    store = S3Store(BucketSettings.from_env(prefix="CATALOG_COPY"))
    copy = catalog_copy.build(conn)
    if payload.get("allow_shrink") is not True:
        catalog_copy.refuse_shrunk(copy, store.get(catalog_copy.FILE_KEY))
    store.put(catalog_copy.FILE_KEY, copy.body, content_type="application/gzip", cache_control="no-store")
    log.info("catalog copy saved: %d bytes, rows %s", len(copy.body), copy.rows)


def save_backup(conn: Connection, job: Jobs) -> None:
    """Back up the whole database to the private `backups` bucket, then delete backups past their retention.

    Nothing is deleted unless the new backup is complete and in the bucket.

    Args:
        conn: Database connection.
        job: The claimed job.

    Raises:
        PermanentJobError: The database has no products, or `BACKUPS_BUCKET` is a bucket others can read.
        BackupError: The dump failed or is incomplete, or it didn't arrive whole in the bucket; the job retries.
    """
    settings = BucketSettings.from_env(prefix="BACKUPS")
    backups.refuse_shared_bucket(settings.bucket)
    store = S3Store(settings)
    taken_at = datetime.now(UTC)
    with TemporaryDirectory(prefix="backup-") as directory:
        path = Path(directory, "postgres.dump")
        backups.dump(conn, path)
        size = path.stat().st_size
        key = backups.save(store, path, taken_at)
    deleted = backups.prune(store, key, taken_at)
    log.info("backup saved: %s, %d bytes; %d old backups deleted", key, size, deleted)


def load_catalog_copy(conn: Connection, job: Jobs) -> None:
    """Load the latest catalog copy, only in an environment known not to be production.

    Skipped, with a warning, while the copy's read-only credentials aren't set, no copy has been saved, or the
    copy is refused (see `catalog_load.load`). What is there is kept.

    Args:
        conn: Database connection.
        job: The claimed job.
    """
    if not production.is_test_environment():
        log.warning("catalog copy not loaded: this is not known to be a test environment")
        return
    try:
        settings = BucketSettings.from_env(prefix="CATALOG_COPY_READ")
    except MissingSettingError as error:
        log.warning("catalog copy not loaded: %s", error)
        return
    body = S3Store(settings).get(catalog_copy.FILE_KEY)
    if body is None:
        log.warning("catalog copy not loaded: none has been saved yet")
        return
    try:
        listed = catalog_load.load(conn, body, labels.load())
    except catalog_load.CopyRefusedError as error:
        log.warning("catalog copy not loaded: %s", error)
        return
    log.info("catalog copy loaded: %d products listed", listed)


HANDLERS: Mapping[str, Handler] = {
    "heartbeat": heartbeat,
    "sync_labels": sync_labels,
    IMPORT_JOB_KIND: _production_only(import_source),
    store_cap.JOB_KIND: apply_store_cap,
    labeling.LABEL_JOB_KIND: _production_only(label_products),
    labeling.POLL_JOB_KIND: _production_only(poll_label_batch),
    images.COPY_JOB_KIND: _production_only(copy_images),
    images.PRUNE_JOB_KIND: prune_images,
    hidden_images.JOB_KIND: sync_hidden_images,
    profile_photos.JOB_KIND: resize_profile_photo,
    refresh.JOB_KIND: _production_only(refresh_product),
    catalog_copy.JOB_KIND: _production_only(save_catalog_copy),
    catalog_load.JOB_KIND: load_catalog_copy,
    backups.JOB_KIND: _production_only(save_backup),
}

FIRST_KINDS: tuple[str, ...] = (profile_photos.JOB_KIND, hidden_images.JOB_KIND, refresh.JOB_KIND)
