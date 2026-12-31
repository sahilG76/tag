"""What the admin app's Spot-check page reads: a random sample of listed, labeled products with their labels."""

from dataclasses import dataclass
from uuid import UUID

from psycopg import Connection

IMAGE_BASE_URL = "https://img.tagapp.style"
IMAGE_WIDTH = 540


@dataclass(frozen=True)
class StyleWeight:
    """One style label on a product.

    Attributes:
        name: The label's name.
        weight: How strongly the product carries it, 0 to 1.
    """

    name: str
    weight: float


@dataclass(frozen=True)
class SampledProduct:
    """A product to spot-check, with what labeling gave it.

    Attributes:
        id: The product.
        title: Its title.
        brand: Its brand, else the store's name.
        url: The product page on the store.
        image_key: Its main photo's key in the images bucket, or None before the photo is copied.
        styles: Its style labels, highest weight first.
        category: Its category label's name, or None when it has none.
        department: Its departments (men, women, unisex), possibly empty.
        fit_note: Labeling's fit note, or None.
    """

    id: UUID
    title: str
    brand: str
    url: str
    image_key: str | None
    styles: tuple[StyleWeight, ...]
    category: str | None
    department: tuple[str, ...]
    fit_note: str | None

    @property
    def image_url(self) -> str | None:
        """The main photo at `IMAGE_WIDTH` wide, or None when the product has no copied photo."""
        return f"{IMAGE_BASE_URL}/{self.image_key}/{IMAGE_WIDTH}.webp" if self.image_key else None


def brands(conn: Connection) -> list[tuple[UUID, str]]:
    """List the shown sources that have listed, labeled products.

    Args:
        conn: Database connection.

    Returns:
        Each source's id and name, by name.
    """
    rows = conn.execute(
        """
        select s.id, s.name from sources s
        where s.hidden_at is null and exists (
          select 1 from products p where p.source_id = s.id and p.listed and p.label_version is not null
        )
        order by lower(s.name), s.id
        """
    ).fetchall()
    return [(row[0], row[1]) for row in rows]


def sample(conn: Connection, size: int, seed: str, source_id: UUID | None = None) -> list[SampledProduct]:
    """Pick listed, labeled products of shown sources at random.

    The order depends only on `seed`, so the same seed gives the same sample.

    Args:
        conn: Database connection.
        size: How many products to return at most.
        seed: Any text; a new one gives a new sample.
        source_id: Only products from this source, when given.

    Returns:
        The products.
    """
    rows = conn.execute(
        """
        select p.id, p.title, coalesce(nullif(p.brand, ''), p.store_name), p.url, p.image_key,
               p.department, p.fit_note,
               coalesce(
                 (select array_agg(l.name order by pl.weight desc, l.name)
                  from product_labels pl join labels l on l.id = pl.label_id
                  where pl.product_id = p.id and l.kind = 'style'),
                 '{}'
               ),
               coalesce(
                 (select array_agg(pl.weight order by pl.weight desc, l.name)
                  from product_labels pl join labels l on l.id = pl.label_id
                  where pl.product_id = p.id and l.kind = 'style'),
                 '{}'
               ),
               (select l.name from product_labels pl join labels l on l.id = pl.label_id
                where pl.product_id = p.id and l.kind = 'category'
                order by pl.weight desc, l.name limit 1)
        from products p join sources s on s.id = p.source_id and s.hidden_at is null
        where p.listed and p.label_version is not null
          and (%(source_id)s::uuid is null or p.source_id = %(source_id)s::uuid)
        order by md5(p.id::text || %(seed)s), p.id
        limit %(size)s
        """,
        {"source_id": source_id, "seed": seed, "size": size},
    ).fetchall()
    return [
        SampledProduct(
            id=product_id,
            title=title,
            brand=brand,
            url=url,
            image_key=image_key,
            styles=tuple(StyleWeight(name, weight) for name, weight in zip(names, weights, strict=True)),
            category=category,
            department=tuple(department),
            fit_note=fit_note,
        )
        for product_id, title, brand, url, image_key, department, fit_note, names, weights, category in rows
    ]
