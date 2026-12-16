"""Write one source's feed to `products`: validate, upsert on `(source_id, external_id)`, mark missing products."""

import hashlib
import json
from collections.abc import Iterable
from dataclasses import dataclass
from datetime import datetime
from uuid import UUID

from psycopg import Connection
from psycopg.types.json import Jsonb
from pydantic import BaseModel


class SourceGoneError(LookupError):
    """The source was deleted before its import was written."""


class EmptyFeedError(RuntimeError):
    """The feed had no products. Recording it as a run would start marking the whole catalog unavailable."""


class FeedImage(BaseModel):
    """A product photo as the feed gives it.

    Attributes:
        url: The photo's URL at the store.
        width: Width in pixels, when the feed gives it.
        height: Height in pixels, when the feed gives it.
    """

    url: str
    width: int | None = None
    height: int | None = None


class FeedProduct(BaseModel):
    """One product, normalized from any feed.

    Attributes:
        external_id: The product's id at the source.
        handle: The store's URL slug, when it has one.
        title: Product title.
        brand: The maker, when the feed names one.
        url: The product page at the store.
        price_cents: The lowest variant price in cents, or None when no variant has a valid price.
        currency: ISO 4217 currency of `price_cents`.
        department: Departments (men, women, unisex) the feed gives; empty when it gives none.
        available: Whether any variant can be bought.
        images: Photos in the store's order, main photo first.
        description: Description HTML.
        product_type: The store's product type.
        tags: The store's tags on the product, for labeling. Not part of `content_hash`.
    """

    external_id: str
    handle: str | None
    title: str
    brand: str | None
    url: str
    price_cents: int | None
    currency: str
    department: list[str]
    available: bool
    images: list[FeedImage]
    description: str
    product_type: str
    tags: list[str] = []

    def content_hash(self) -> str:
        """SHA-256 over title, description, images and product type: what image copying and labeling read.

        Returns:
            The hex digest.
        """
        content = {
            "title": self.title,
            "description": self.description,
            "images": [image.model_dump() for image in self.images],
            "product_type": self.product_type,
        }
        return hashlib.sha256(json.dumps(content, sort_keys=True, ensure_ascii=False).encode()).hexdigest()

    def problems(self, store_name: str) -> list[str]:
        """Why the product can't be listed: image, title, price and store must be present and well-formed.

        Args:
            store_name: The store the product is listed under.

        Returns:
            One short reason per failed check; empty when the product is valid.
        """
        found = []
        if not self.images or not self.images[0].url.startswith("https://"):
            found.append("image")
        if not self.title:
            found.append("title")
        if self.price_cents is None or self.price_cents <= 0:
            found.append("price")
        if not store_name.strip() or not self.url.startswith("https://"):
            found.append("store")
        return found


@dataclass(frozen=True)
class ImportReport:
    """What one import run wrote.

    Attributes:
        seen: Distinct products in the feed.
        inserted: Products new to the catalog.
        changed: Existing products whose content hash changed.
        invalid: Products stored unlisted because they failed validation.
        unavailable: Products newly marked unavailable after missing from the feed.
        started_at: The run's time, now `sources.last_import_at`.
    """

    seen: int
    inserted: int
    changed: int
    invalid: int
    unavailable: int
    started_at: datetime


_UPSERT = """
insert into products (
  source_id, external_id, handle, title, brand, store_name, url, price_cents, currency, department,
  availability, listed, content_hash, source_images, description, product_type, retailer_tags, text_imported_at,
  last_seen_at
)
values (
  %(source_id)s, %(external_id)s, %(handle)s, %(title)s, %(brand)s, %(store_name)s, %(url)s, %(price_cents)s,
  %(currency)s, %(department)s, %(availability)s, %(listed)s, %(content_hash)s, %(source_images)s,
  %(description)s, %(product_type)s, %(retailer_tags)s, now(), now()
)
on conflict (source_id, external_id) do update set
  handle = excluded.handle,
  title = excluded.title,
  brand = excluded.brand,
  store_name = excluded.store_name,
  url = excluded.url,
  price_cents = excluded.price_cents,
  currency = excluded.currency,
  department = case when excluded.department = '{}' then products.department else excluded.department end,
  availability = excluded.availability,
  listed = excluded.listed,
  content_hash = excluded.content_hash,
  source_images = excluded.source_images,
  description = excluded.description,
  product_type = excluded.product_type,
  retailer_tags = excluded.retailer_tags,
  text_imported_at = coalesce(products.text_imported_at, excluded.text_imported_at),
  last_seen_at = excluded.last_seen_at
returning old.id is null, old.content_hash is distinct from new.content_hash
"""


def _unique(products: Iterable[FeedProduct]) -> list[FeedProduct]:
    by_id: dict[str, FeedProduct] = {}
    for product in products:
        by_id.setdefault(product.external_id, product)
    return list(by_id.values())


def write_feed(
    conn: Connection,
    source_id: UUID,
    products: Iterable[FeedProduct],
    *,
    dropped: int = 0,
    fetch_started_at: datetime | None = None,
) -> ImportReport | None:
    """Write a source's complete feed in one transaction, unless the source is paused by then.

    Every product is upserted with `last_seen_at` at the run's time, and listed only when valid. Price,
    availability and listing update every run; a department the feed doesn't give keeps its stored value.
    An available product missing from this run and the one before it becomes unavailable. The run's time
    then becomes `sources.last_import_at`, which is how the next run knows what the previous run saw.
    The run's counts are added to `import_runs` in the same transaction, so a written feed always has its run.

    Args:
        conn: Database connection in autocommit mode.
        source_id: The source the feed belongs to.
        products: Every product in the feed. The first of any repeated `external_id` wins.
        dropped: Products in the feed dropped before writing for having no id.
        fetch_started_at: When the run started fetching the feed; the transaction's start when None.

    Returns:
        What was written, or None when the source is paused and nothing was written.

    Raises:
        SourceGoneError: The source no longer exists.
        EmptyFeedError: `products` is empty.
    """
    feed = _unique(products)
    if not feed:
        raise EmptyFeedError(source_id)
    with conn.transaction():
        row = conn.execute(
            "select name, status, last_import_at, now() from sources where id = %s for update", (source_id,)
        ).fetchone()
        if row is None:
            raise SourceGoneError(source_id)
        store_name, status, previous_run, started_at = row
        if status == "paused":
            return None
        rows = []
        for product in feed:
            problems = product.problems(store_name)
            rows.append(
                {
                    "source_id": source_id,
                    "external_id": product.external_id,
                    "handle": product.handle,
                    "title": product.title,
                    "brand": product.brand,
                    "store_name": store_name,
                    "url": product.url,
                    "price_cents": product.price_cents,
                    "currency": product.currency,
                    "department": product.department,
                    "availability": "available" if product.available else "unavailable",
                    "listed": not problems,
                    "content_hash": product.content_hash(),
                    "source_images": Jsonb([image.model_dump() for image in product.images]),
                    "description": product.description,
                    "product_type": product.product_type,
                    "retailer_tags": product.tags,
                }
            )
        inserted = changed = 0
        with conn.cursor() as cur:
            cur.executemany(_UPSERT, rows, returning=True)
            while True:
                is_new, is_changed = cur.fetchone() or (False, False)
                inserted += is_new
                changed += is_changed and not is_new
                if not cur.nextset():
                    break
        unavailable = 0
        if previous_run is not None:
            unavailable = conn.execute(
                """
                update products set availability = 'unavailable'
                where source_id = %s and availability = 'available' and last_seen_at < %s
                """,
                (source_id, previous_run),
            ).rowcount
        conn.execute("update sources set last_import_at = %s where id = %s", (started_at, source_id))
        report = ImportReport(
            seen=len(feed),
            inserted=inserted,
            changed=changed,
            invalid=sum(not row["listed"] for row in rows),
            unavailable=unavailable,
            started_at=started_at,
        )
        conn.execute(
            """
            insert into import_runs (source_id, started_at, seen, dropped, inserted, changed, invalid, unavailable)
            values (%s, %s, %s, %s, %s, %s, %s, %s)
            """,
            (
                source_id,
                fetch_started_at or started_at,
                report.seen,
                dropped,
                report.inserted,
                report.changed,
                report.invalid,
                report.unavailable,
            ),
        )
    return report
