"""The store cap: each source shows at most `config.STORE_PRODUCT_CAP` products, and the rest are hidden.

A hidden product has `listed = false` and keeps its row, labels and photos, so raising the cap brings it back on
the source's next import. Tagged products always stay and take places first. The import picks from the products it
read (`catalog.write_feed`); this module hides what the import didn't read, and caps sources whose import fails
or is paused.
"""

import logging
from uuid import UUID

from psycopg import Connection

from tag_pipeline import config

log = logging.getLogger(__name__)

JOB_KIND = "apply_store_cap"
HIDE_BATCH_SIZE = 500

_VALID = """
  p.title <> '' and p.price_cents > 0 and btrim(p.store_name) <> '' and p.url like 'https://%%'
  and coalesce(p.source_images -> 0 ->> 'url', '') like 'https://%%'
"""


def tagged_products(conn: Connection, source_id: UUID) -> dict[str, bool]:
    """A source's products that someone has tagged.

    Args:
        conn: Database connection.
        source_id: The source.

    Returns:
        Whether each product's stored data can be listed, by `external_id`.
    """
    rows = conn.execute(
        f"""
        select p.external_id, {_VALID} from products p
        where p.source_id = %s and exists (select from tags t where t.product_id = p.id)
        """,
        (source_id,),
    ).fetchall()
    return {external_id: bool(valid) for external_id, valid in rows}


def enforce(conn: Connection, source_id: UUID) -> int:
    """List a source's tagged products and hide its products over the cap, `HIDE_BATCH_SIZE` at a time.

    Tagged products are never hidden. The rest keep their place by when the feed last had them, then in stock
    before sold out, then newest first: a later import's products are newer, and within one import ids follow the
    feed's order, which is newest first. Running it again on the same data changes nothing.

    Args:
        conn: Database connection in autocommit mode, so each batch holds its row locks only briefly.
        source_id: The source.

    Returns:
        How many products were hidden.
    """
    conn.execute(
        f"""
        update products p set listed = true
        where p.source_id = %s and not p.listed and {_VALID}
          and exists (select from tags t where t.product_id = p.id)
        """,
        (source_id,),
    )
    over_cap = [
        row[0]
        for row in conn.execute(
            """
            select id from (
              select p.id, t.tagged, row_number() over (
                order by t.tagged desc, p.last_seen_at desc, p.availability = 'available' desc,
                         p.first_seen_at desc, p.id
              ) as place
              from products p
              cross join lateral (select exists (select from tags where product_id = p.id) as tagged) t
              where p.source_id = %s and p.listed
            ) placed
            where place > %s and not tagged
            """,
            (source_id, config.STORE_PRODUCT_CAP),
        )
    ]
    hidden = 0
    for start in range(0, len(over_cap), HIDE_BATCH_SIZE):
        hidden += conn.execute(
            """
            update products p set listed = false
            where p.id = any(%s) and p.listed and not exists (select from tags t where t.product_id = p.id)
            """,
            (over_cap[start : start + HIDE_BATCH_SIZE],),
        ).rowcount
    return hidden


def enforce_all(conn: Connection) -> int:
    """Apply the cap to every source, paused ones included. A hidden brand is left as it was.

    Args:
        conn: Database connection in autocommit mode.

    Returns:
        How many products were hidden.
    """
    total = 0
    for source_id, name in conn.execute("select id, name from sources where hidden_at is null order by id").fetchall():
        hidden = enforce(conn, source_id)
        if hidden:
            log.info("source %s (%s): %d products over the cap hidden", source_id, name, hidden)
        total += hidden
    return total
