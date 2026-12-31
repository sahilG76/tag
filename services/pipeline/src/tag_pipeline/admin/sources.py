"""The curated brand list in `sources`: add, pause, hide, permission notes, and queuing an import."""

from typing import Literal
from urllib.parse import urlsplit
from uuid import UUID

from psycopg import Connection
from psycopg.rows import class_row
from psycopg.types.json import Jsonb
from pydantic import BaseModel, JsonValue, field_validator, model_validator

from tag_pipeline import hidden_images, jobs
from tag_pipeline.schema import Sources

IMPORT_JOB_KIND = "import_source"


class SourceNotFoundError(LookupError):
    """No source has the given id."""


class SourceExistsError(ValueError):
    """A source with that domain already exists."""


class SourcePausedError(RuntimeError):
    """A paused source cannot be imported."""


def bare_domain(value: str) -> str:
    """Reduce a domain or URL to its bare host, without scheme, path, query string or `www.`.

    Args:
        value: A domain such as `brand.com`, or a URL such as `https://www.brand.com/shop?ref=x`.

    Returns:
        The host, lower case.

    Raises:
        ValueError: It doesn't look like a domain.
    """
    value = value.strip().lower()
    host = urlsplit(value if "//" in value else f"//{value}").hostname or ""
    if "." not in host:
        raise ValueError("Domain must look like brand.com")
    return host.removeprefix("www.")


class SourceHiddenError(RuntimeError):
    """A hidden source cannot be imported."""


class NewSource(BaseModel):
    """A source to add.

    Attributes:
        kind: `shopify` (imports from the store's `products.json`) or `affiliate` (imports a feed file).
        name: Brand name shown in the admin app.
        domain: The store's domain, without scheme or path.
        feed_url: The affiliate feed's URL. Required for affiliate sources.
        permission_note: Who allowed us to list the brand, and how.
    """

    kind: Literal["shopify", "affiliate"]
    name: str
    domain: str
    feed_url: str | None = None
    permission_note: str | None = None

    @field_validator("name")
    @classmethod
    def _name_present(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("Name is required")
        return value

    @field_validator("domain")
    @classmethod
    def _bare_domain(cls, value: str) -> str:
        return bare_domain(value)

    @field_validator("feed_url", "permission_note")
    @classmethod
    def _blank_is_none(cls, value: str | None) -> str | None:
        return (value or "").strip() or None

    @model_validator(mode="after")
    def _affiliate_needs_feed(self) -> NewSource:
        if self.kind == "affiliate" and not self.feed_url:
            raise ValueError("An affiliate source needs a feed URL")
        if self.feed_url and urlsplit(self.feed_url).scheme not in ("http", "https"):
            raise ValueError("Feed URL must start with http:// or https://")
        return self


def list_sources(conn: Connection) -> list[Sources]:
    """List every source, by name.

    Args:
        conn: Database connection.

    Returns:
        The sources.
    """
    with conn.cursor(row_factory=class_row(Sources)) as cur:
        return cur.execute("select * from sources order by lower(name), id").fetchall()


def badges(source: Sources) -> str:
    """The source's state as Streamlit badges, for the pages that list sources.

    Args:
        source: The source.

    Returns:
        Markdown: Active or Paused, and Hidden when the brand is hidden.
    """
    status = ":orange-badge[Paused]" if source.status == "paused" else ":green-badge[Active]"
    return f"{status} :red-badge[Hidden]" if source.hidden_at else status


def add_source(conn: Connection, source: NewSource) -> Sources:
    """Add an active source, unless one with the same domain exists.

    Args:
        conn: Database connection.
        source: The validated source.

    Returns:
        The new row.

    Raises:
        SourceExistsError: A source with that domain already exists.
    """
    with conn.cursor(row_factory=class_row(Sources)) as cur:
        row = cur.execute(
            """
            insert into sources (kind, name, domain, feed_url, permission_note)
            values (%s, %s, %s, %s, %s)
            on conflict (lower(domain)) do nothing
            returning *
            """,
            (source.kind, source.name, source.domain, source.feed_url, source.permission_note),
        ).fetchone()
    if row is None:
        raise SourceExistsError(source.domain)
    return row


def set_status(conn: Connection, source_id: UUID, status: Literal["active", "paused"]) -> None:
    """Pause or resume a source. A paused source is skipped by imports.

    Args:
        conn: Database connection.
        source_id: The source.
        status: `active` or `paused`.

    Raises:
        SourceNotFoundError: No source has that id.
    """
    if conn.execute("update sources set status = %s where id = %s", (status, source_id)).rowcount != 1:
        raise SourceNotFoundError(source_id)


def set_hidden(conn: Connection, source_id: UUID, *, hidden: bool) -> None:
    """Hide a brand from the whole app, or show it again, and queue the update of its photos.

    Only `sources.hidden_at` changes, so showing it again brings back exactly what showed before. The
    `catalog_products` view applies it to everything the API reads. A hidden source is not imported, refreshed or
    labeled, whatever its status.

    Args:
        conn: Database connection in autocommit mode.
        source_id: The source.
        hidden: Whether to hide it.

    Raises:
        SourceNotFoundError: No source has that id.
    """
    with conn.transaction():
        updated = conn.execute(
            "update sources set hidden_at = case when %s then coalesce(hidden_at, now()) end where id = %s",
            (hidden, source_id),
        ).rowcount
        if updated != 1:
            raise SourceNotFoundError(source_id)
        jobs.enqueue(conn, hidden_images.JOB_KIND)


def set_permission_note(conn: Connection, source_id: UUID, note: str) -> None:
    """Replace a source's permission note. A blank note clears it.

    Args:
        conn: Database connection.
        source_id: The source.
        note: Who allowed us to list the brand, and how.

    Raises:
        SourceNotFoundError: No source has that id.
    """
    cur = conn.execute("update sources set permission_note = %s where id = %s", (note.strip() or None, source_id))
    if cur.rowcount != 1:
        raise SourceNotFoundError(source_id)


def import_now(conn: Connection, source_id: UUID) -> UUID | None:
    """Queue an import of one source, unless one is already queued or running for it.

    Args:
        conn: Database connection in autocommit mode.
        source_id: The source.

    Returns:
        The new job's id, or None when an import of this source was already pending.

    Raises:
        SourceNotFoundError: No source has that id.
        SourcePausedError: The source is paused.
        SourceHiddenError: The source is hidden.
    """
    payload: dict[str, JsonValue] = {"source_id": str(source_id)}
    with conn.transaction():
        row = conn.execute("select status, hidden_at from sources where id = %s for update", (source_id,)).fetchone()
        if row is None:
            raise SourceNotFoundError(source_id)
        status, hidden_at = row
        if hidden_at is not None:
            raise SourceHiddenError(source_id)
        if status == "paused":
            raise SourcePausedError(source_id)
        pending = conn.execute(
            """
            select exists (
              select 1 from jobs where kind = %s and payload @> %s and status in ('queued', 'running')
            )
            """,
            (IMPORT_JOB_KIND, Jsonb(payload)),
        ).fetchone()
        if pending and pending[0]:
            return None
        return jobs.enqueue(conn, IMPORT_JOB_KIND, payload)


def pending_imports(conn: Connection) -> set[UUID]:
    """Find the sources with an import queued or running.

    Args:
        conn: Database connection.

    Returns:
        Their ids.
    """
    rows = conn.execute(
        """
        select distinct (payload ->> 'source_id')::uuid from jobs
        where kind = %s and status in ('queued', 'running') and payload ? 'source_id'
        """,
        (IMPORT_JOB_KIND,),
    ).fetchall()
    return {row[0] for row in rows}
