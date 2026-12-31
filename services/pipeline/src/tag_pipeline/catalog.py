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

from tag_pipeline import config, departments, store_cap
from tag_pipeline.colors import Color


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
        colors: The product's colors, from `colors.of_product`. Not part of `content_hash`.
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
    colors: list[Color] = []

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

    def fills_cap(self, store_name: str) -> bool:
        """Whether the product counts toward filling the store's cap: valid and in stock.

        Args:
            store_name: The store the product is listed under.

        Returns:
            True for a product that can be listed and bought.
        """
        return self.available and not self.problems(store_name)


@dataclass(frozen=True)
class ImportReport:
    """What one import run wrote.

    Attributes:
        seen: Distinct products in the feed.
        inserted: Products new to the catalog.
        changed: Existing products whose content hash changed.
        invalid: Products stored unlisted because they failed validation. Products over the store cap don't count.
        unavailable: Products newly marked unavailable after missing from the feed.
        started_at: The run's time. After a complete read it is also `sources.last_import_at`.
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
  availability, listed, content_hash, source_images, description, product_type, retailer_tags, colors,
  text_imported_at, last_seen_at
)
values (
  %(source_id)s, %(external_id)s, %(handle)s, %(title)s, %(brand)s, %(store_name)s, %(url)s, %(price_cents)s,
  %(currency)s, %(department)s, %(availability)s, %(listed)s, %(content_hash)s, %(source_images)s,
  %(description)s, %(product_type)s, %(retailer_tags)s, %(colors)s, now(), now()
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
  colors = excluded.colors,
  text_imported_at = coalesce(products.text_imported_at, excluded.text_imported_at),
  last_seen_at = excluded.last_seen_at
returning old.id is null, old.content_hash is distinct from new.content_hash
"""


def _unique(products: Iterable[FeedProduct]) -> list[FeedProduct]:
    by_id: dict[str, FeedProduct] = {}
    for product in products:
        by_id.setdefault(product.external_id, product)
    return list(by_id.values())


def _shown(conn: Connection, source_id: UUID, store_name: str, feed: list[FeedProduct]) -> set[str]:
    valid = [product for product in feed if not product.problems(store_name)]
    read = {product.external_id for product in feed}
    tagged = store_cap.tagged_products(conn, source_id)
    shown = {product.external_id for product in valid if product.external_id in tagged}
    unread_tagged = sum(is_valid for external_id, is_valid in tagged.items() if external_id not in read)
    places = max(0, config.STORE_PRODUCT_CAP - len(shown) - unread_tagged)
    untagged = [product for product in valid if product.external_id not in tagged]
    in_stock_first = sorted(untagged, key=lambda product: not product.available)
    return shown | {product.external_id for product in in_stock_first[:places]}


def set_departments(conn: Connection, source_id: UUID) -> int:
    """Apply the rules in `departments` to a source's listed products.

    The import runs it after each write and labeling after each batch, so neither leaves a department the rules
    would change.

    Args:
        conn: Database connection, inside the caller's transaction.
        source_id: The source.

    Returns:
        How many products got another department.
    """
    listed = conn.execute(
        "select id, product_type, title, handle, department from products where source_id = %s and listed order by id",
        (source_id,),
    ).fetchall()
    own = [
        departments.from_product(stored, product_type, title, handle)
        for _, product_type, title, handle, stored in listed
    ]
    known = [
        department
        for department, (_, product_type, title, *_) in zip(own, listed, strict=True)
        if department and departments.is_clothing(product_type, title)
    ]
    store = departments.of_store(known)
    mostly_mens = departments.is_mostly_mens(known)
    changes = [
        (department, product_id, stored)
        for own_department, (product_id, product_type, title, _, stored) in zip(own, listed, strict=True)
        if (department := departments.from_store(own_department, store, product_type, title, mostly_mens=mostly_mens))
        != stored
    ]
    with conn.cursor() as cur:
        cur.executemany("update products set department = %s where id = %s and department = %s", changes)
    return len(changes)


def write_feed(
    conn: Connection,
    source_id: UUID,
    products: Iterable[FeedProduct],
    *,
    dropped: int = 0,
    complete: bool = True,
    fetch_started_at: datetime | None = None,
) -> ImportReport | None:
    """Write what was read of a source's feed in one transaction, unless the source is paused or hidden by then.

    Every product is upserted with `last_seen_at` at the run's time. It is listed only when valid and within
    `config.STORE_PRODUCT_CAP`: tagged products first, then in stock, then sold out, each in feed order. Price,
    availability and listing update every run; a department the feed doesn't give keeps its stored value, and
    the rules in `departments` then fill in or correct those of the source's listed products.
    Products not read keep their listing until `store_cap.enforce`.

    Only a complete read says anything about missing products: an available product missing from this complete
    read and the one before it becomes unavailable, and the run's time becomes `sources.last_import_at`, which
    is how the next complete read knows what this one saw. A partial read does neither.
    The run's counts are added to `import_runs` in the same transaction, so a written feed always has its run.

    Args:
        conn: Database connection in autocommit mode.
        source_id: The source the feed belongs to.
        products: The products read, newest first. The first of any repeated `external_id` wins.
        dropped: Products in the feed dropped before writing for having no id.
        complete: Whether the whole feed was read, not just enough of it to fill the cap.
        fetch_started_at: When the run started fetching the feed; the transaction's start when None.

    Returns:
        What was written, or None when the source is paused or hidden and nothing was written.

    Raises:
        SourceGoneError: The source no longer exists.
        EmptyFeedError: `products` is empty.
    """
    feed = _unique(products)
    if not feed:
        raise EmptyFeedError(source_id)
    with conn.transaction():
        row = conn.execute(
            "select name, status, hidden_at, last_import_at, now() from sources where id = %s for update", (source_id,)
        ).fetchone()
        if row is None:
            raise SourceGoneError(source_id)
        store_name, status, hidden_at, previous_run, started_at = row
        if status == "paused" or hidden_at is not None:
            return None
        shown = _shown(conn, source_id, store_name, feed)
        rows = []
        for product in feed:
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
                    "listed": product.external_id in shown,
                    "content_hash": product.content_hash(),
                    "source_images": Jsonb([image.model_dump() for image in product.images]),
                    "description": product.description,
                    "product_type": product.product_type,
                    "retailer_tags": product.tags,
                    "colors": product.colors,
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
        set_departments(conn, source_id)
        unavailable = 0
        if complete and previous_run is not None:
            unavailable = conn.execute(
                """
                update products set availability = 'unavailable'
                where source_id = %s and availability = 'available' and last_seen_at < %s
                """,
                (source_id, previous_run),
            ).rowcount
        if complete:
            conn.execute("update sources set last_import_at = %s where id = %s", (started_at, source_id))
        report = ImportReport(
            seen=len(feed),
            inserted=inserted,
            changed=changed,
            invalid=sum(bool(product.problems(store_name)) for product in feed),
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
