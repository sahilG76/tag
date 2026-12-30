"""Bulk add: check a pasted list of domains for a public Shopify feed and add the working ones as sources."""

import html
import logging
import re
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from enum import StrEnum

import httpx
from psycopg import Connection

from tag_pipeline import shopify
from tag_pipeline.admin import sources
from tag_pipeline.shopify import Throttle

log = logging.getLogger(__name__)

MAX_DOMAINS = 100
CHECK_TIMEOUT = httpx.Timeout(10.0)
PERMISSION_NOTE = "Public Shopify feed (products.json). No permission from the brand yet; internal testing only."
_PASSWORD_PAGE = re.compile(
    r"""<body[^>]*\bclass=["'][^"']*\btemplate-password\b|<form[^>]*\baction=["']/password["']""", re.IGNORECASE
)
_TITLE = re.compile(r"<title[^>]*>(.*?)</title>", re.IGNORECASE | re.DOTALL)


class Outcome(StrEnum):
    """What bulk add did with one pasted line."""

    ADDED = "Added"
    ALREADY_A_SOURCE = "Already a source"
    NO_FEED = "Not Shopify / no feed"
    LOCKED = "Locked (password or 401)"
    NOT_A_DOMAIN = "Not a domain"
    ERROR = "Error"


@dataclass(frozen=True)
class Line:
    """One pasted line, reduced to its domain.

    Attributes:
        text: The line as pasted, trimmed.
        domain: Its bare domain, or None when it doesn't look like one.
    """

    text: str
    domain: str | None


@dataclass(frozen=True)
class Result:
    """The outcome for one pasted line.

    Attributes:
        entry: The domain, or the line as pasted when it isn't one.
        outcome: What happened.
        name: The new source's name, when added.
        reason: Why it failed, for `ERROR`.
    """

    entry: str
    outcome: Outcome
    name: str | None = None
    reason: str | None = None

    @property
    def label(self) -> str:
        """The outcome as shown in the admin app, with the reason for an error."""
        return f"{self.outcome.value}: {self.reason}" if self.reason else self.outcome.value


class TooManyDomainsError(ValueError):
    """More than `MAX_DOMAINS` domains were pasted at once."""


def parse(text: str) -> list[Line]:
    """Split pasted text into one entry per non-blank line, dropping repeats of a domain.

    Args:
        text: Domains or URLs, one per line.

    Returns:
        The lines in pasted order, each domain once.

    Raises:
        TooManyDomainsError: There are more than `MAX_DOMAINS` entries.
    """
    lines: list[Line] = []
    seen: set[str] = set()
    for raw in text.splitlines():
        if not (entry := raw.strip()):
            continue
        try:
            domain: str | None = sources.bare_domain(entry)
        except ValueError:
            domain = None
        key = domain or entry
        if key in seen:
            continue
        seen.add(key)
        lines.append(Line(entry, domain))
    if len(lines) > MAX_DOMAINS:
        raise TooManyDomainsError(f"Paste at most {MAX_DOMAINS} domains at a time ({len(lines)} pasted)")
    return lines


@dataclass(frozen=True)
class FeedCheck:
    """What a domain's `/products.json` showed.

    Attributes:
        outcome: `ADDED` when the feed works, else `NO_FEED` or `LOCKED`.
        name: The store's own name, when the feed works and the store gives one.
    """

    outcome: Outcome
    name: str | None = None


def check_feed(http: httpx.Client, domain: str, throttle: Throttle) -> FeedCheck:
    """Check whether a domain serves a public Shopify `products.json` with products, and find the store's name.

    A store whose feed is public but whose homepage is its password page (a redirect to `/password`, or
    Shopify's password template served in place) isn't launched yet, so it counts as locked.

    Args:
        http: Client from `shopify.client`.
        domain: The bare domain.
        throttle: The domain's throttle.

    Returns:
        The check's result.
    """
    throttle.wait()
    try:
        response = http.get(
            f"https://{domain}/products.json", params={"limit": shopify.PAGE_SIZE}, timeout=CHECK_TIMEOUT
        )
    except httpx.HTTPError:
        return FeedCheck(Outcome.NO_FEED)
    if _is_password_page(response):
        return FeedCheck(Outcome.LOCKED)
    if not response.is_success:
        return FeedCheck(Outcome.NO_FEED)
    try:
        body = response.json()
    except ValueError:
        return FeedCheck(Outcome.NO_FEED)
    products = body.get("products") if isinstance(body, dict) else None
    if not isinstance(products, list) or not products:
        return FeedCheck(Outcome.NO_FEED)
    throttle.wait()
    try:
        home: httpx.Response | None = http.get(
            f"https://{domain}/", headers={"Accept": "text/html"}, timeout=CHECK_TIMEOUT
        )
    except httpx.HTTPError:
        home = None
    if home is not None and _is_password_page(home):
        return FeedCheck(Outcome.LOCKED)
    return FeedCheck(Outcome.ADDED, _meta_name(http, domain, throttle) or _title(home))


def _is_password_page(response: httpx.Response) -> bool:
    if response.status_code == 401 or response.url.path.rstrip("/").endswith("/password"):
        return True
    return "html" in response.headers.get("content-type", "") and bool(_PASSWORD_PAGE.search(response.text))


def _meta_name(http: httpx.Client, domain: str, throttle: Throttle) -> str | None:
    throttle.wait()
    try:
        meta = http.get(f"https://{domain}/meta.json", timeout=CHECK_TIMEOUT)
        body = meta.json() if meta.is_success else None
    except httpx.HTTPError, ValueError:
        body = None
    name = body.get("name") if isinstance(body, dict) else None
    return name.strip() if isinstance(name, str) and name.strip() else None


def _title(home: httpx.Response | None) -> str | None:
    match = _TITLE.search(home.text) if home is not None and home.is_success else None
    title = " ".join(html.unescape(match[1]).split()) if match else ""
    return title or None


def _existing_domains(conn: Connection) -> set[str]:
    return {row[0] for row in conn.execute("select lower(domain) from sources").fetchall()}


def bulk_add(
    conn: Connection,
    http: httpx.Client,
    lines: list[Line],
    progress: Callable[[int, Line], None] = lambda _done, _line: None,
    interval: float = shopify.MIN_REQUEST_INTERVAL,
) -> Iterator[Result]:
    """Check each domain's feed and add the working ones as active Shopify sources, queuing one import each.

    Each line is added and its import queued in one transaction. A line that fails is reported as an
    `ERROR` and the run goes on. Each result is logged, so `scripts/catalog-status` can read it later.

    Args:
        conn: Database connection in autocommit mode.
        http: Client from `shopify.client`.
        lines: Entries from `parse`.
        progress: Called before each entry with how many are done and the entry.
        interval: Minimum seconds between two requests to one domain.

    Yields:
        One result per entry, in order, as each finishes.
    """
    existing = _existing_domains(conn)
    for done, line in enumerate(lines):
        progress(done, line)
        result = _result(conn, http, line, existing, interval)
        log.info("bulk add: %s: %s", result.entry, result.label)
        yield result


def _result(conn: Connection, http: httpx.Client, line: Line, existing: set[str], interval: float) -> Result:
    if line.domain is None:
        return Result(line.text, Outcome.NOT_A_DOMAIN)
    try:
        return _add_line(conn, http, line.domain, existing, interval)
    except Exception as error:
        return Result(line.domain, Outcome.ERROR, reason=_short_reason(error))


def _add_line(conn: Connection, http: httpx.Client, domain: str, existing: set[str], interval: float) -> Result:
    if domain in existing:
        return Result(domain, Outcome.ALREADY_A_SOURCE)
    check = check_feed(http, domain, Throttle(interval))
    if check.outcome is not Outcome.ADDED:
        return Result(domain, check.outcome)
    new = sources.NewSource(kind="shopify", name=check.name or domain, domain=domain, permission_note=PERMISSION_NOTE)
    try:
        with conn.transaction():
            source = sources.add_source(conn, new)
            sources.import_now(conn, source.id)
    except sources.SourceExistsError:
        return Result(domain, Outcome.ALREADY_A_SOURCE)
    return Result(domain, Outcome.ADDED, source.name)


def _short_reason(error: Exception) -> str:
    detail = str(error).strip().splitlines()[0] if str(error).strip() else ""
    reason = f"{type(error).__name__}: {detail}" if detail else type(error).__name__
    return reason if len(reason) <= 100 else f"{reason[:99]}…"
