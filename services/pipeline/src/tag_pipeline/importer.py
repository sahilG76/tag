"""The `import_source` job: fetch one source's feed and write it to the catalog."""

import logging
from collections.abc import Iterator
from dataclasses import dataclass
from datetime import UTC, datetime
from uuid import UUID

import httpx
from psycopg import Connection
from psycopg.rows import class_row

from tag_pipeline import catalog, config, shopify, store_cap
from tag_pipeline.catalog import FeedProduct, ImportReport
from tag_pipeline.jobs import PermanentJobError
from tag_pipeline.schema import Sources
from tag_pipeline.shopify import StoreMeta
from tag_pipeline.store_client import RefusedRequestError

log = logging.getLogger(__name__)


@dataclass(frozen=True)
class FeedRead:
    """What was read of a store's feed.

    Attributes:
        products: The products read, in feed order.
        dropped: Products dropped for having no id.
        complete: Whether the feed was read to its end.
    """

    products: list[FeedProduct]
    dropped: int
    complete: bool


def read_until_filled(
    pages: Iterator[list[dict[str, object]]], domain: str, store_name: str, currency: str
) -> FeedRead:
    """Read pages until `config.STORE_PRODUCT_CAP` products that can be listed and are in stock were seen.

    Args:
        pages: The feed's pages, from `shopify.fetch_pages`.
        domain: The store's domain.
        store_name: The store the products are listed under.
        currency: The store's currency.

    Returns:
        The products read, and whether that was the whole feed.
    """
    products: list[FeedProduct] = []
    filling: set[str] = set()
    dropped = 0
    for page in pages:
        for raw in page:
            product = shopify.normalize(raw, domain, currency)
            if product is None:
                dropped += 1
                continue
            products.append(product)
            if product.fills_cap(store_name):
                filling.add(product.external_id)
        if len(filling) >= config.STORE_PRODUCT_CAP:
            return FeedRead(products, dropped, complete=len(page) < shopify.PAGE_SIZE)
    return FeedRead(products, dropped, complete=True)


def _record_store(conn: Connection, source: Sources, meta: StoreMeta, has_policy: bool | None) -> None:
    conn.execute(
        """
        update sources set
          shop_id = coalesce(%s, shop_id),
          country = coalesce(%s, country),
          currency = %s,
          has_shipping_policy = coalesce(%s, has_shipping_policy)
        where id = %s
        """,
        (meta.shop_id, meta.country, meta.currency, has_policy, source.id),
    )
    log.info(
        "store %s: shop id %s, country %s, currency %s, shipping policy %s",
        source.domain,
        meta.shop_id or "missing",
        meta.country or "missing",
        meta.currency,
        {True: "found", False: "not found", None: "unknown"}[has_policy],
    )


def import_source(
    conn: Connection, source_id: UUID, transport: httpx.BaseTransport | None = None
) -> ImportReport | None:
    """Import one source up to the store cap, unless it is paused or hidden, and record the run in `import_runs`.

    The feed is read only until the cap can be filled. Once the products read are written, products over the cap
    are hidden (`store_cap.enforce`). What the store says about itself (shop id, country, currency, and
    whether it has a shipping policy page) is saved on the source; a missing answer keeps the last one.

    Both are checked before fetching and again when the feed is written, so a source paused or hidden
    while its job was queued or running is not imported.

    Args:
        conn: Database connection in autocommit mode.
        source_id: The source to import.
        transport: Transport to use instead of the network, for tests.

    Returns:
        What was written, or None when the source is paused or hidden.

    Raises:
        PermanentJobError: The source doesn't exist, its kind has no importer yet, or its feed fails in a way
            retrying won't fix: a client error other than 429, a request `store_client` refuses, too many
            redirects, a response that isn't the JSON expected, no currency, too many pages, or no products.
    """
    with conn.cursor(row_factory=class_row(Sources)) as cur:
        source = cur.execute("select * from sources where id = %s", (source_id,)).fetchone()
    if source is None:
        raise PermanentJobError(f"source {source_id} does not exist")
    if source.status == "paused":
        log.info("source %s (%s) is paused; import skipped", source.id, source.name)
        return None
    if source.hidden_at is not None:
        log.info("source %s (%s) is hidden; import skipped", source.id, source.name)
        return None
    if source.kind != "shopify":
        raise PermanentJobError(f"source {source.id} is {source.kind}; only shopify sources can be imported")

    log.info("importing %s (%s)", source.domain, source.id)
    started_at = datetime.now(UTC)
    throttle = shopify.THROTTLES.for_domain(source.domain)
    try:
        with shopify.client(transport) as http:
            meta = shopify.fetch_meta(http, source.domain, throttle)
            feed = read_until_filled(
                shopify.fetch_pages(http, source.domain, throttle), source.domain, source.name, meta.currency
            )
            has_policy = shopify.has_shipping_policy(http, source.domain, throttle)
    except (shopify.TooManyPagesError, RefusedRequestError, httpx.TooManyRedirects, ValueError) as error:
        raise PermanentJobError(f"feed of {source.domain} can't be imported: {error}") from error
    except httpx.HTTPStatusError as error:
        status = error.response.status_code
        if 400 <= status < 500 and status != 429:
            raise PermanentJobError(f"{error.request.url} answered {status}") from error
        raise

    _record_store(conn, source, meta, has_policy)
    try:
        report = catalog.write_feed(
            conn,
            source.id,
            feed.products,
            dropped=feed.dropped,
            complete=feed.complete,
            fetch_started_at=started_at,
        )
    except catalog.SourceGoneError as error:
        raise PermanentJobError(f"source {source_id} was deleted during its import") from error
    except catalog.EmptyFeedError as error:
        raise PermanentJobError(f"{source.domain} returned no products") from error
    if report is None:
        log.info("source %s (%s) was paused or hidden during its import; nothing written", source.id, source.name)
        return None
    hidden = store_cap.enforce(conn, source.id)
    log.info(
        "imported %s (%s): %d read%s, %d dropped for having no id, %d new, %d changed, %d invalid, "
        "%d now unavailable, %d unread products over the cap hidden",
        source.name,
        source.id,
        report.seen,
        "" if feed.complete else " (cap filled, rest of the feed not read)",
        feed.dropped,
        report.inserted,
        report.changed,
        report.invalid,
        report.unavailable,
        hidden,
    )
    return report
