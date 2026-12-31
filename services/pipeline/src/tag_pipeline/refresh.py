"""Product refresh: re-fetch one Shopify product and update its price and availability, per Tech Spec §4.5.

The API calls the worker's `POST /internal/refresh/{productId}` when Tag detail opens a product not refreshed
in the last hour, and queues a `refresh_product` job when that call doesn't answer in time.

A refresh runs in three steps, so the store request holds no database connection: `load` reads what to fetch,
`fetch` asks the store, waiting on the store's shared throttle, and `store` writes the answer.
"""

import logging
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass
from datetime import UTC, datetime
from email.utils import parsedate_to_datetime
from enum import StrEnum
from http import HTTPStatus
from uuid import UUID

import httpx
from psycopg import Connection
from pydantic import ValidationError

from tag_pipeline import shopify
from tag_pipeline.shopify import LiveProduct

log = logging.getLogger(__name__)

JOB_KIND = "refresh_product"
TIMEOUT = httpx.Timeout(10.0)
DEFAULT_PAUSE_SECONDS = 15 * 60
MAX_PAUSE_SECONDS = 24 * 60 * 60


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
        SKIPPED: Nothing was written and the store wasn't asked again: the product was already refreshed since
            the time given, the store's answer didn't parse, or the store answered 429 or is paused after one.
    """

    UPDATED = "updated"
    GONE = "gone"
    SKIPPED = "skipped"


@dataclass(frozen=True)
class Target:
    """A product to refresh and where its store keeps it.

    Attributes:
        product_id: The product's id.
        external_id: The product's id at the store.
        domain: The store's domain.
        handle: The product's handle at the store.
    """

    product_id: UUID
    external_id: str
    domain: str
    handle: str


class StorePauses:
    """Stores whose refreshes are paused after they answered 429, safe to share between threads.

    Only refreshes check it: the nightly import is never paused.

    Args:
        clock: Monotonic clock, `time.monotonic` by default.
        now: Wall clock, for `Retry-After` dates.
    """

    def __init__(
        self,
        clock: Callable[[], float] = time.monotonic,
        now: Callable[[], datetime] = lambda: datetime.now(UTC),
    ) -> None:
        self._clock = clock
        self._now = now
        self._lock = threading.Lock()
        self._until: dict[str, float] = {}

    def is_paused(self, domain: str) -> bool:
        """Whether refreshes of `domain` are paused now.

        Args:
            domain: The store's domain.

        Returns:
            True until the pause ends.
        """
        with self._lock:
            until = self._until.get(domain.lower())
            if until is None:
                return False
            if self._clock() < until:
                return True
            del self._until[domain.lower()]
            return False

    def pause(self, domain: str, retry_after: str | None) -> float:
        """Pause refreshes of `domain` for its `Retry-After`, or `DEFAULT_PAUSE_SECONDS` without a usable one.

        Args:
            domain: The store's domain.
            retry_after: The 429 answer's `Retry-After` header: seconds or an HTTP date.

        Returns:
            How many seconds the pause lasts, at most `MAX_PAUSE_SECONDS`.
        """
        seconds = min(self._seconds(retry_after), MAX_PAUSE_SECONDS)
        with self._lock:
            self._until[domain.lower()] = self._clock() + seconds
        return seconds

    def _seconds(self, retry_after: str | None) -> float:
        value = (retry_after or "").strip()
        if value.isdigit():
            return float(value) if int(value) > 0 else DEFAULT_PAUSE_SECONDS
        try:
            when = parsedate_to_datetime(value)
        except TypeError, ValueError:
            return DEFAULT_PAUSE_SECONDS
        if when.tzinfo is None:
            return DEFAULT_PAUSE_SECONDS
        seconds = (when - self._now()).total_seconds()
        return seconds if seconds > 0 else DEFAULT_PAUSE_SECONDS


PAUSES = StorePauses()
"""The worker process's paused stores."""

Answer = LiveProduct | Refresh
"""What the store said: the live product, `GONE`, or `SKIPPED` for an answer that didn't parse."""


def load(conn: Connection, product_id: UUID, unless_refreshed_since: datetime | None = None) -> Target | None:
    """Read what to fetch for a product.

    Args:
        conn: Database connection.
        product_id: The product to refresh.
        unless_refreshed_since: Return None when `refreshed_at` is at or after this time.

    Returns:
        The target, or None when the product was refreshed since `unless_refreshed_since`.

    Raises:
        ProductNotFoundError: No product has the id.
        NotRefreshableError: The source is paused, hidden or isn't Shopify, or the product has no handle.
    """
    row = conn.execute(
        """
        select p.external_id, p.handle, p.refreshed_at, s.kind,
               case when s.hidden_at is null then s.status else 'hidden' end, s.domain
        from products p join sources s on s.id = p.source_id
        where p.id = %s
        """,
        (product_id,),
    ).fetchone()
    if row is None:
        raise ProductNotFoundError(product_id)
    external_id, handle, refreshed_at, kind, status, domain = row
    if kind != "shopify" or status != "active" or not handle:
        raise NotRefreshableError(f"product {product_id} ({kind}, {status}, handle {handle!r}) can't be refreshed")
    if unless_refreshed_since is not None and refreshed_at is not None and refreshed_at >= unless_refreshed_since:
        return None
    return Target(product_id=product_id, external_id=external_id, domain=domain, handle=handle)


def fetch(target: Target, transport: httpx.BaseTransport | None = None) -> Answer:
    """Ask the store for the product's `/products/<handle>.js`, waiting on the store's `shopify.THROTTLES` first.

    A store paused in `PAUSES` isn't asked. A store that answers 429 is paused there for its `Retry-After`, or
    `DEFAULT_PAUSE_SECONDS`, so refreshes never use up the request budget the nightly import needs.

    Args:
        target: The product, from `load`.
        transport: Transport to use instead of the network, for tests.

    Returns:
        The live product, `Refresh.GONE` when the store has no product at the handle or the handle names
        another product, or `Refresh.SKIPPED` when the answer doesn't parse, the store answered 429, or the
        store is paused.

    Raises:
        httpx.HTTPError: The store request failed, other than with 429.
        shopify.MalformedResponseError: The store's answer isn't a JSON object.
    """
    if PAUSES.is_paused(target.domain):
        log.info("product %s: refreshes of %s are paused", target.product_id, target.domain)
        return Refresh.SKIPPED
    try:
        with shopify.client(transport) as http:
            http.timeout = TIMEOUT
            raw = shopify.fetch_live_product(
                http, target.domain, target.handle, shopify.THROTTLES.for_domain(target.domain)
            )
    except httpx.HTTPStatusError as error:
        if error.response.status_code != HTTPStatus.TOO_MANY_REQUESTS:
            raise
        seconds = PAUSES.pause(target.domain, error.response.headers.get("Retry-After"))
        log.warning("%s answered 429; refreshes of it paused for %.0f s", target.domain, seconds)
        return Refresh.SKIPPED
    if raw is None:
        return Refresh.GONE
    try:
        product = LiveProduct.model_validate(raw)
    except ValidationError:
        log.warning("product %s: %s/products/%s.js didn't parse", target.product_id, target.domain, target.handle)
        return Refresh.SKIPPED
    if str(product.id) != target.external_id:
        return Refresh.GONE
    return product


def store(conn: Connection, target: Target, answer: Answer) -> Refresh:
    """Write the store's answer: price, availability and `refreshed_at` for a live product.

    A product gone from its store keeps its data and only has `refreshed_at` moved, so it isn't asked again
    within the hour. A `SKIPPED` answer writes nothing.

    Args:
        conn: Database connection.
        target: The product, from `load`.
        answer: What `fetch` returned.

    Returns:
        What the refresh did.
    """
    if answer is Refresh.SKIPPED:
        return Refresh.SKIPPED
    if answer is Refresh.GONE:
        conn.execute("update products set refreshed_at = now() where id = %s", (target.product_id,))
        log.info(
            "product %s is gone from %s/products/%s; stored data kept", target.product_id, target.domain, target.handle
        )
        return Refresh.GONE
    assert isinstance(answer, LiveProduct)
    conn.execute(
        "update products set price_cents = %s, availability = %s, refreshed_at = now() where id = %s",
        (answer.price_min, "available" if answer.available else "unavailable", target.product_id),
    )
    log.info("product %s refreshed from %s", target.product_id, target.domain)
    return Refresh.UPDATED


def refresh_product(
    conn: Connection,
    product_id: UUID,
    *,
    unless_refreshed_since: datetime | None = None,
    transport: httpx.BaseTransport | None = None,
) -> Refresh:
    """Load, fetch and store one product on one connection, for the `refresh_product` job.

    Args:
        conn: Database connection in autocommit mode.
        product_id: The product to refresh.
        unless_refreshed_since: Skip the store when `refreshed_at` is at or after this time.
        transport: Transport to use instead of the network, for tests.

    Returns:
        What the refresh did.

    Raises:
        ProductNotFoundError: No product has the id.
        NotRefreshableError: The source is paused or isn't Shopify, or the product has no handle.
        httpx.HTTPError: The store request failed.
        shopify.MalformedResponseError: The store's answer isn't a JSON object.
    """
    target = load(conn, product_id, unless_refreshed_since)
    if target is None:
        return Refresh.SKIPPED
    return store(conn, target, fetch(target, transport))
