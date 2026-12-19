"""Bulk add: check a pasted list of domains for a public Shopify feed and add the working ones as sources."""

import html
import re
from collections.abc import Callable
from dataclasses import dataclass
from enum import StrEnum

import httpx
from psycopg import Connection

from tag_pipeline import shopify
from tag_pipeline.admin import sources
from tag_pipeline.shopify import Throttle

MAX_DOMAINS = 100
CHECK_TIMEOUT = httpx.Timeout(10.0)
PERMISSION_NOTE = "Public Shopify feed (products.json). No permission from the brand yet; internal testing only."
_TITLE = re.compile(r"<title[^>]*>(.*?)</title>", re.IGNORECASE | re.DOTALL)


class Outcome(StrEnum):
    """What bulk add did with one pasted line."""

    ADDED = "Added"
    ALREADY_A_SOURCE = "Already a source"
    NO_FEED = "Not Shopify / no feed"
    LOCKED = "Locked (password or 401)"
    NOT_A_DOMAIN = "Not a domain"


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
    """

    entry: str
    outcome: Outcome
    name: str | None = None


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

    Args:
        http: Client from `shopify.client`.
        domain: The bare domain.
        throttle: The domain's throttle.

    Returns:
        The check's result.
    """
    throttle.wait()
    try:
        response = http.get(f"https://{domain}/products.json", params={"limit": 1}, timeout=CHECK_TIMEOUT)
    except httpx.HTTPError:
        return FeedCheck(Outcome.NO_FEED)
    if response.status_code == 401 or response.url.path.rstrip("/").endswith("/password"):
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
    return FeedCheck(Outcome.ADDED, _store_name(http, domain, throttle))


def _store_name(http: httpx.Client, domain: str, throttle: Throttle) -> str | None:
    throttle.wait()
    try:
        meta = http.get(f"https://{domain}/meta.json", timeout=CHECK_TIMEOUT)
        body = meta.json() if meta.is_success else None
    except httpx.HTTPError, ValueError:
        body = None
    name = body.get("name") if isinstance(body, dict) else None
    if isinstance(name, str) and name.strip():
        return name.strip()
    throttle.wait()
    try:
        home = http.get(f"https://{domain}/", headers={"Accept": "text/html"}, timeout=CHECK_TIMEOUT)
    except httpx.HTTPError:
        return None
    match = _TITLE.search(home.text) if home.is_success else None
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
) -> list[Result]:
    """Check each domain's feed and add the working ones as active Shopify sources, queuing one import each.

    Args:
        conn: Database connection in autocommit mode.
        http: Client from `shopify.client`.
        lines: Entries from `parse`.
        progress: Called before each entry with how many are done and the entry.
        interval: Minimum seconds between two requests to one domain.

    Returns:
        One result per entry, in order.
    """
    existing = _existing_domains(conn)
    results: list[Result] = []
    for done, line in enumerate(lines):
        progress(done, line)
        if line.domain is None:
            results.append(Result(line.text, Outcome.NOT_A_DOMAIN))
            continue
        if line.domain in existing:
            results.append(Result(line.domain, Outcome.ALREADY_A_SOURCE))
            continue
        check = check_feed(http, line.domain, Throttle(interval))
        if check.outcome is not Outcome.ADDED:
            results.append(Result(line.domain, check.outcome))
            continue
        source = sources.add_source(
            conn,
            sources.NewSource(
                kind="shopify",
                name=check.name or line.domain,
                domain=line.domain,
                permission_note=PERMISSION_NOTE,
            ),
        )
        sources.import_now(conn, source.id)
        existing.add(line.domain)
        results.append(Result(line.domain, Outcome.ADDED, source.name))
    return results
