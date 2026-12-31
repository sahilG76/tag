import logging
from collections.abc import Callable, Iterator
from pathlib import Path
from uuid import UUID

import httpx
import pytest
from psycopg import Connection
from pydantic import JsonValue

from tag_pipeline import jobs, shopify, store_client
from tag_pipeline.admin import bulk_add, sources
from tag_pipeline.admin.bulk_add import Line, Outcome, Result, TooManyDomainsError
from tag_pipeline.admin.sources import NewSource
from tag_pipeline.shopify import Throttle

PASSWORD_PAGE = (Path(__file__).parent / "fixtures" / "shopify_password_page.html").read_text()
PRODUCTS = {"products": [{"id": 1, "title": "Tee"}]}

Handler = Callable[[httpx.Request], httpx.Response]


def _store(
    products: httpx.Response,
    meta: httpx.Response | None = None,
    home: httpx.Response | None = None,
) -> Handler:
    def handle(request: httpx.Request) -> httpx.Response:
        match request.url.path:
            case "/products.json":
                return products
            case "/meta.json":
                return meta or httpx.Response(404)
            case "/":
                return home or httpx.Response(404)
            case "/password":
                return httpx.Response(200, text="<title>Opening soon</title>")
        return httpx.Response(404)

    return handle


def _full_page_only(request: httpx.Request) -> httpx.Response:
    if request.url.path != "/products.json":
        return httpx.Response(404)
    full_page = request.url.params.get("limit") == str(shopify.PAGE_SIZE)
    return httpx.Response(200, json=PRODUCTS if full_page else {"products": []})


STORES: dict[str, Handler] = {
    "fullpage.example.com": _full_page_only,
    "named.example.com": _store(httpx.Response(200, json=PRODUCTS), httpx.Response(200, json={"name": " Named Co "})),
    "titled.example.com": _store(
        httpx.Response(200, json=PRODUCTS),
        httpx.Response(200, json={"currency": "USD"}),
        httpx.Response(200, text="<html><head><title>\n  Titled &amp; Co\n</title></head></html>"),
    ),
    "plain.example.com": _store(httpx.Response(200, json=PRODUCTS)),
    "empty.example.com": _store(httpx.Response(200, json={"products": []})),
    "html.example.com": _store(httpx.Response(200, text="<html>not a feed</html>")),
    "missing.example.com": _store(httpx.Response(404)),
    "auth.example.com": _store(httpx.Response(401)),
    "prelaunch.example.com": _store(
        httpx.Response(200, json=PRODUCTS),
        httpx.Response(200, json={"name": "Prelaunch"}),
        httpx.Response(302, headers={"Location": "https://prelaunch.example.com/password"}),
    ),
    "inplace.example.com": _store(
        httpx.Response(200, json=PRODUCTS),
        httpx.Response(200, json={"name": "In Place"}),
        httpx.Response(200, html=PASSWORD_PAGE),
    ),
    "password.example.com": _store(httpx.Response(302, headers={"Location": "https://password.example.com/password"})),
}


def _route(request: httpx.Request) -> httpx.Response:
    if request.url.host == "down.example.com":
        raise httpx.ConnectError("refused", request=request)
    return STORES[request.url.host](request)


@pytest.fixture
def http() -> Iterator[httpx.Client]:
    with shopify.client(httpx.MockTransport(_route)) as client:
        yield client


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    conn.execute("truncate sources cascade")
    yield conn


def test_parses_one_domain_per_line_and_strips_urls() -> None:
    text = "\n  https://WWW.Brand.example.com/collections/all?ref=x  \n\nother.example.com\nnot a domain\n"

    assert bulk_add.parse(text) == [
        Line("https://WWW.Brand.example.com/collections/all?ref=x", "brand.example.com"),
        Line("other.example.com", "other.example.com"),
        Line("not a domain", None),
    ]


def test_parse_keeps_each_domain_once() -> None:
    lines = bulk_add.parse("brand.example.com\nhttps://www.brand.example.com/\nBRAND.example.com")

    assert lines == [Line("brand.example.com", "brand.example.com")]


def test_parse_refuses_more_than_the_limit() -> None:
    text = "\n".join(f"brand{i}.example.com" for i in range(bulk_add.MAX_DOMAINS + 1))

    with pytest.raises(TooManyDomainsError, match="at most 100"):
        bulk_add.parse(text)
    assert len(bulk_add.parse("\n".join(text.splitlines()[:-1]))) == bulk_add.MAX_DOMAINS


@pytest.mark.parametrize(
    ("domain", "outcome", "name"),
    [
        ("named.example.com", Outcome.ADDED, "Named Co"),
        ("titled.example.com", Outcome.ADDED, "Titled & Co"),
        ("plain.example.com", Outcome.ADDED, None),
        ("fullpage.example.com", Outcome.ADDED, None),
        ("empty.example.com", Outcome.NO_FEED, None),
        ("html.example.com", Outcome.NO_FEED, None),
        ("missing.example.com", Outcome.NO_FEED, None),
        ("down.example.com", Outcome.NO_FEED, None),
        ("auth.example.com", Outcome.LOCKED, None),
        ("password.example.com", Outcome.LOCKED, None),
        ("prelaunch.example.com", Outcome.LOCKED, None),
        ("inplace.example.com", Outcome.LOCKED, None),
    ],
)
def test_checks_a_feed(http: httpx.Client, domain: str, outcome: Outcome, name: str | None) -> None:
    check = bulk_add.check_feed(http, domain, Throttle(0))

    assert (check.outcome, check.name) == (outcome, name)


def test_check_sends_the_importer_user_agent() -> None:
    agents: list[str] = []

    def record(request: httpx.Request) -> httpx.Response:
        agents.append(request.headers["User-Agent"])
        return httpx.Response(404)

    with shopify.client(httpx.MockTransport(record)) as client:
        bulk_add.check_feed(client, "brand.example.com", Throttle(0))

    assert agents == [store_client.USER_AGENT]


def test_check_spaces_requests_to_a_domain(http: httpx.Client) -> None:
    slept: list[float] = []
    now = [0.0]

    def sleep(seconds: float) -> None:
        slept.append(seconds)
        now[0] += seconds

    bulk_add.check_feed(http, "titled.example.com", Throttle(0.5, clock=lambda: now[0], sleep=sleep))

    assert slept == [0.5, 0.5]


def test_adds_working_stores_and_queues_their_imports(db: Connection, http: httpx.Client) -> None:
    sources.add_source(db, NewSource(kind="affiliate", name="Old", domain="Named.example.com", feed_url="https://f"))
    lines = bulk_add.parse(
        "https://www.named.example.com/\ntitled.example.com\nplain.example.com\nhtml.example.com\n"
        "auth.example.com\nnope\nplain.example.com/shop"
    )
    seen: list[tuple[int, str]] = []

    results = list(bulk_add.bulk_add(db, http, lines, lambda done, line: seen.append((done, line.text)), interval=0))

    assert results == [
        Result("named.example.com", Outcome.ALREADY_A_SOURCE),
        Result("titled.example.com", Outcome.ADDED, "Titled & Co"),
        Result("plain.example.com", Outcome.ADDED, "plain.example.com"),
        Result("html.example.com", Outcome.NO_FEED),
        Result("auth.example.com", Outcome.LOCKED),
        Result("nope", Outcome.NOT_A_DOMAIN),
    ]
    assert [done for done, _ in seen] == list(range(6))
    added = [s for s in sources.list_sources(db) if s.kind == "shopify"]
    assert [(s.name, s.domain, s.status, s.permission_note) for s in added] == [
        ("plain.example.com", "plain.example.com", "active", bulk_add.PERMISSION_NOTE),
        ("Titled & Co", "titled.example.com", "active", bulk_add.PERMISSION_NOTE),
    ]
    assert sources.pending_imports(db) == {s.id for s in added}
    assert db.execute("select count(*) from jobs").fetchone() == (2,)


def test_a_second_run_finds_the_stores_already_added(db: Connection, http: httpx.Client) -> None:
    lines = bulk_add.parse("plain.example.com")
    list(bulk_add.bulk_add(db, http, lines, interval=0))

    assert list(bulk_add.bulk_add(db, http, lines, interval=0)) == [
        Result("plain.example.com", Outcome.ALREADY_A_SOURCE)
    ]
    assert len(sources.list_sources(db)) == 1
    assert db.execute("select count(*) from jobs").fetchone() == (1,)


def test_a_source_added_during_the_run_is_reported_as_already_a_source(db: Connection, http: httpx.Client) -> None:
    lines = bulk_add.parse("plain.example.com\ntitled.example.com")
    run = bulk_add.bulk_add(db, http, lines, interval=0)

    assert next(run) == Result("plain.example.com", Outcome.ADDED, "plain.example.com")
    sources.add_source(db, NewSource(kind="shopify", name="Elsewhere", domain="TITLED.example.com"))

    assert list(run) == [Result("titled.example.com", Outcome.ALREADY_A_SOURCE)]
    assert sorted(s.name for s in sources.list_sources(db)) == ["Elsewhere", "plain.example.com"]
    assert db.execute("select count(*) from jobs").fetchone() == (1,)


def test_a_failing_line_is_rolled_back_and_the_run_goes_on(
    db: Connection, http: httpx.Client, monkeypatch: pytest.MonkeyPatch
) -> None:
    real_enqueue = jobs.enqueue
    failures = [RuntimeError("queue is down\nsecond line")]

    def enqueue(conn: Connection, kind: str, payload: JsonValue = None) -> UUID:
        if failures:
            raise failures.pop()
        return real_enqueue(conn, kind, payload)

    monkeypatch.setattr(jobs, "enqueue", enqueue)
    lines = bulk_add.parse("plain.example.com\ntitled.example.com")

    results = list(bulk_add.bulk_add(db, http, lines, interval=0))

    assert results == [
        Result("plain.example.com", Outcome.ERROR, reason="RuntimeError: queue is down"),
        Result("titled.example.com", Outcome.ADDED, "Titled & Co"),
    ]
    assert results[0].label == "Error: RuntimeError: queue is down"
    assert [s.domain for s in sources.list_sources(db)] == ["titled.example.com"]
    assert db.execute("select count(*) from jobs").fetchone() == (1,)


def test_every_result_is_logged(db: Connection, http: httpx.Client, caplog: pytest.LogCaptureFixture) -> None:
    lines = bulk_add.parse("named.example.com\nmissing.example.com\nnot a domain")

    with caplog.at_level(logging.INFO, logger="tag_pipeline.admin.bulk_add"):
        list(bulk_add.bulk_add(db, http, lines, interval=0))

    assert caplog.messages == [
        "bulk add: named.example.com: Added",
        "bulk add: missing.example.com: Not Shopify / no feed",
        "bulk add: not a domain: Not a domain",
    ]
