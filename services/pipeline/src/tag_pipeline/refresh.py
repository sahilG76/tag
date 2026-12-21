"""Product refresh: re-fetch one Shopify product and update its price and availability, per Tech Spec §4.5.

The API calls the worker's `POST /internal/refresh/{productId}` when Tag detail opens a product not refreshed
in the last hour, and queues a `refresh_product` job when that call doesn't answer in time.
"""

import logging
from datetime import datetime
from enum import StrEnum
from uuid import UUID

import httpx
from psycopg import Connection

from tag_pipeline import shopify

log = logging.getLogger(__name__)

JOB_KIND = "refresh_product"
TIMEOUT = httpx.Timeout(10.0)
THROTTLES = shopify.DomainThrottles(shopify.MIN_REQUEST_INTERVAL)


class ProductNotFoundError(LookupError):
    """No product has the id."""


class NotRefreshableError(ValueError):
    """The product can't be refreshed: its source isn't an active Shopify store, or it has no handle."""


class Refresh(StrEnum):
    """What a refresh did.

    Attributes:
        UPDATED: The store answered with the product; its price and availability are current.
        GONE: The store has no product at the handle any more, or the handle now names another product.
            The stored data is kept, and the nightly import marks it unavailable once it's missing there.
        SKIPPED: The product was already refreshed since the time given, so the store wasn't asked.
    """

    UPDATED = "updated"
    GONE = "gone"
    SKIPPED = "skipped"


def refresh_product(
    conn: Connection,
    product_id: UUID,
    *,
    unless_refreshed_since: datetime | None = None,
    throttles: shopify.DomainThrottles | None = None,
    transport: httpx.BaseTransport | None = None,
) -> Refresh:
    """Fetch one product from its Shopify store and update its price, availability and `refreshed_at`.

    Requests share `throttles` with every other refresh in the process, so a store gets at most one refresh
    request per `shopify.MIN_REQUEST_INTERVAL`. A price the store gives that doesn't parse keeps the stored one.

    Args:
        conn: Database connection in autocommit mode.
        product_id: The product to refresh.
        unless_refreshed_since: Skip the store when `refreshed_at` is at or after this time.
        throttles: Per-domain throttles, `THROTTLES` when None.
        transport: Transport to use instead of the network, for tests.

    Returns:
        What the refresh did.

    Raises:
        ProductNotFoundError: No product has the id.
        NotRefreshableError: The source is paused or isn't Shopify, or the product has no handle.
        httpx.HTTPError: The store request failed.
        shopify.MalformedResponseError: The store's answer isn't the JSON expected.
    """
    row = conn.execute(
        """
        select p.external_id, p.handle, p.currency, p.refreshed_at, s.kind, s.status, s.domain
        from products p join sources s on s.id = p.source_id
        where p.id = %s
        """,
        (product_id,),
    ).fetchone()
    if row is None:
        raise ProductNotFoundError(product_id)
    external_id, handle, currency, refreshed_at, kind, status, domain = row
    if kind != "shopify" or status != "active" or not handle:
        raise NotRefreshableError(f"product {product_id} ({kind}, {status}, handle {handle!r}) can't be refreshed")
    if unless_refreshed_since is not None and refreshed_at is not None and refreshed_at >= unless_refreshed_since:
        return Refresh.SKIPPED

    with shopify.client(transport) as http:
        http.timeout = TIMEOUT
        raw = shopify.fetch_product(http, domain, handle, throttles or THROTTLES)
    product = shopify.normalize(raw, domain, currency) if raw is not None else None
    if product is None or product.external_id != external_id:
        conn.execute("update products set refreshed_at = now() where id = %s", (product_id,))
        log.info("product %s is gone from %s/products/%s; stored data kept", product_id, domain, handle)
        return Refresh.GONE
    conn.execute(
        """
        update products
        set price_cents = coalesce(%s, price_cents), availability = %s, refreshed_at = now()
        where id = %s
        """,
        (product.price_cents, "available" if product.available else "unavailable", product_id),
    )
    log.info("product %s refreshed from %s", product_id, domain)
    return Refresh.UPDATED
