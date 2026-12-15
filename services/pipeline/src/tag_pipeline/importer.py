"""The `import_source` job: fetch one source's feed and write it to the catalog."""

import logging
from datetime import UTC, datetime
from uuid import UUID

import httpx
from psycopg import Connection
from psycopg.rows import class_row

from tag_pipeline import catalog, import_health, shopify
from tag_pipeline.catalog import ImportReport
from tag_pipeline.jobs import PermanentJobError
from tag_pipeline.schema import Sources

log = logging.getLogger(__name__)


def import_source(
    conn: Connection, source_id: UUID, transport: httpx.BaseTransport | None = None
) -> ImportReport | None:
    """Import one source, unless it is paused, and record the run's counts in `import_runs`.

    The source's status is checked before fetching and again when the feed is written, so a source
    paused while its job was queued or running is not imported.

    Args:
        conn: Database connection in autocommit mode.
        source_id: The source to import.
        transport: Transport to use instead of the network, for tests.

    Returns:
        What was written, or None when the source is paused.

    Raises:
        PermanentJobError: The source doesn't exist, its kind has no importer yet, or its feed fails in a way
            retrying won't fix: a client error other than 429, a response that isn't the JSON expected, no
            currency, too many pages, or no products.
    """
    with conn.cursor(row_factory=class_row(Sources)) as cur:
        source = cur.execute("select * from sources where id = %s", (source_id,)).fetchone()
    if source is None:
        raise PermanentJobError(f"source {source_id} does not exist")
    if source.status == "paused":
        log.info("source %s (%s) is paused; import skipped", source.id, source.name)
        return None
    if source.kind != "shopify":
        raise PermanentJobError(f"source {source.id} is {source.kind}; only shopify sources can be imported")

    started_at = datetime.now(UTC)
    throttle = shopify.Throttle(shopify.MIN_REQUEST_INTERVAL)
    try:
        with shopify.client(transport) as http:
            currency = shopify.fetch_currency(http, source.domain, throttle)
            raw_products = list(shopify.fetch_products(http, source.domain, throttle))
    except (shopify.TooManyPagesError, ValueError) as error:
        raise PermanentJobError(f"feed of {source.domain} can't be imported: {error}") from error
    except httpx.HTTPStatusError as error:
        status = error.response.status_code
        if 400 <= status < 500 and status != 429:
            raise PermanentJobError(f"{error.request.url} answered {status}") from error
        raise
    products = [p for raw in raw_products if (p := shopify.normalize(raw, source.domain, currency)) is not None]

    try:
        report = catalog.write_feed(conn, source.id, products)
    except catalog.SourceGoneError as error:
        raise PermanentJobError(f"source {source_id} was deleted during its import") from error
    except catalog.EmptyFeedError as error:
        raise PermanentJobError(f"{source.domain} returned no products") from error
    if report is None:
        log.info("source %s (%s) was paused during its import; nothing written", source.id, source.name)
        return None
    dropped = len(raw_products) - len(products)
    import_health.record_run(conn, source.id, started_at, report, dropped)
    log.info(
        "imported %s (%s): %d in feed, %d dropped for having no id, %d new, %d changed, %d invalid, %d now unavailable",
        source.name,
        source.id,
        report.seen,
        dropped,
        report.inserted,
        report.changed,
        report.invalid,
        report.unavailable,
    )
    return report
