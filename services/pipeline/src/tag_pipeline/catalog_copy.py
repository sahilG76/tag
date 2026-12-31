"""The catalog copy: production's product tables as one private file, which test environments load.

Only the tables and columns in `COPIED` are ever read, so a new column stays out until it is added there.
The file is gzipped JSON lines. The first line is `{"format", "created_at", "tables": {table: [column]}}`; each
later line is `{"table", "rows"}` with up to `ROWS_PER_LINE` rows, in foreign-key order.
"""

import gzip
import json
import logging
import zlib
from collections.abc import Mapping
from dataclasses import dataclass
from datetime import datetime, timedelta
from io import BytesIO

from psycopg import Connection, sql

from tag_pipeline.admin.sources import IMPORT_JOB_KIND
from tag_pipeline.images import COPY_JOB_KIND
from tag_pipeline.jobs import PermanentJobError
from tag_pipeline.store_cap import JOB_KIND as STORE_CAP_JOB_KIND

log = logging.getLogger(__name__)

JOB_KIND = "save_catalog_copy"
FILE_KEY = "latest.json.gz"
FORMAT = 1
ROWS_PER_LINE = 1000
RECHECK_AFTER = timedelta(minutes=10)
MAX_WAIT = timedelta(hours=6)
WAITS_FOR = (IMPORT_JOB_KIND, STORE_CAP_JOB_KIND, COPY_JOB_KIND)

COPIED: Mapping[str, tuple[str, ...]] = {
    "sources": ("id", "kind", "name", "domain", "status", "hidden_at"),
    "labels": ("id", "slug", "name", "kind", "definition", "status", "merged_into", "created_at"),
    "products": (
        "id",
        "source_id",
        "external_id",
        "handle",
        "title",
        "brand",
        "store_name",
        "url",
        "price_cents",
        "currency",
        "department",
        "fit_note",
        "availability",
        "listed",
        "image_key",
        "image_w",
        "image_h",
        "blurhash",
        "label_version",
        "label_ids",
        "first_seen_at",
        "last_seen_at",
        "refreshed_at",
        "product_type",
        "colors",
    ),
    "product_images": ("product_id", "position", "key", "w", "h"),
    "product_labels": ("product_id", "label_id", "weight", "label_version"),
    "onboarding_labels": ("position", "label_id"),
}
"""Every table and column in the copy, in foreign-key order. Product data only: nothing about people."""


class PersonalDataError(PermanentJobError):
    """A table in the copy holds, or leads to, personal data."""


class EmptyCatalogError(PermanentJobError):
    """The catalog shows no products, so it must not replace the last good copy."""


class ShrunkCatalogError(PermanentJobError):
    """The shown catalog lost more than half its products, so it must not replace the last good copy."""


@dataclass(frozen=True)
class CatalogCopy:
    """A finished copy, ready to upload.

    Attributes:
        body: The gzipped file.
        rows: How many rows of each table it holds.
        listed: How many of its products are listed.
    """

    body: bytes
    rows: dict[str, int]
    listed: int


def personal_tables(conn: Connection) -> set[str]:
    """Find the tables that hold personal data or lead to it.

    Args:
        conn: Database connection.

    Returns:
        `user`, every table with a chain of foreign keys to it, and every table with a column named after a
        user, owner, email or phone.
    """
    rows = conn.execute(
        """
        with recursive leads_to_user as (
          select '"user"'::regclass::oid as id
          union
          select c.conrelid from pg_constraint c join leads_to_user u on c.confrelid = u.id where c.contype = 'f'
        )
        select relname from pg_class where oid in (select id from leads_to_user)
        union
        select table_name from information_schema.columns
        where table_schema = 'public' and column_name ~* '(user|owner|email|phone)'
        """
    ).fetchall()
    return {row[0] for row in rows}


def build(conn: Connection, copied: Mapping[str, tuple[str, ...]] = COPIED) -> CatalogCopy:
    """Read the copied tables in one consistent, read-only snapshot.

    Args:
        conn: Database connection in autocommit mode.
        copied: The columns to read, by table.

    Returns:
        The file and its row counts.

    Raises:
        PersonalDataError: A table in `copied` holds or leads to personal data. Nothing is read from it.
        EmptyCatalogError: No product is listed.
    """
    buffer = BytesIO()
    counts: dict[str, int] = {}
    with conn.transaction():
        conn.execute("set transaction isolation level repeatable read, read only")
        personal = personal_tables(conn) & set(copied)
        if personal:
            raise PersonalDataError(f"refusing to copy tables with personal data: {', '.join(sorted(personal))}")
        row = conn.execute("select now(), (select count(*) from products where listed)").fetchone()
        assert row is not None
        created_at, listed = row
        if not listed:
            raise EmptyCatalogError("no product is listed; the last copy is kept")
        with gzip.GzipFile(fileobj=buffer, mode="wb") as file:
            manifest = {"format": FORMAT, "created_at": created_at.isoformat(), "tables": copied}
            file.write(json.dumps(manifest).encode() + b"\n")
            for table, columns in copied.items():
                counts[table] = _write_table(conn, file, table, columns)
    return CatalogCopy(body=buffer.getvalue(), rows=counts, listed=listed)


def refuse_shrunk(copy: CatalogCopy, previous: bytes | None) -> None:
    """Refuse a copy that lists fewer than half the products of the last one.

    Args:
        copy: The new copy.
        previous: The last saved file, or None when there is none. One that can't be read is not compared.

    Raises:
        ShrunkCatalogError: The shown catalog shrank by more than half.
    """
    if previous is None:
        return
    try:
        listed_before = _listed(previous)
    except (OSError, EOFError, zlib.error, ValueError, KeyError) as error:
        log.warning("the last catalog copy can't be read, so the new one replaces it: %r", error)
        return
    if copy.listed * 2 < listed_before:
        raise ShrunkCatalogError(
            f"the catalog lists {copy.listed} products and the last copy {listed_before}; the last copy is kept"
        )


def _listed(body: bytes) -> int:
    lines = (json.loads(line) for line in gzip.decompress(body).splitlines()[1:])
    return sum(row["listed"] for line in lines if line["table"] == "products" for row in line["rows"])


def _write_table(conn: Connection, file: gzip.GzipFile, table: str, columns: tuple[str, ...]) -> int:
    query = sql.SQL("select row_to_json(t)::text from (select {} from {} order by 1, 2) t").format(
        sql.SQL(", ").join(map(sql.Identifier, columns)), sql.Identifier(table)
    )
    count = 0
    with conn.cursor(name="catalog_copy") as cur:
        cur.execute(query)
        while rows := cur.fetchmany(ROWS_PER_LINE):
            line = f'{{"table":{json.dumps(table)},"rows":[{",".join(row[0] for row in rows)}]}}\n'
            file.write(line.encode())
            count += len(rows)
    return count


def should_wait(conn: Connection, waiting_since: datetime) -> bool:
    """Whether imports, the store cap or photo copying are still going, so a copy now would be incomplete.

    Args:
        conn: Database connection.
        waiting_since: When the copy first became due.

    Returns:
        True while any of them is queued or running, for at most `MAX_WAIT`.
    """
    row = conn.execute(
        """
        select now() < %s + %s
          and exists (select from jobs where kind = any(%s) and status in ('queued', 'running'))
        """,
        (waiting_since, MAX_WAIT, list(WAITS_FOR)),
    ).fetchone()
    return bool(row and row[0])
