from collections.abc import Iterator
from uuid import uuid7

import pytest
from psycopg import Connection
from psycopg.errors import UniqueViolation
from pydantic import ValidationError

from tag_pipeline.admin import sources
from tag_pipeline.admin.sources import NewSource, SourceExistsError, SourceNotFoundError, SourcePausedError


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    conn.execute("truncate sources cascade")
    yield conn


def _shopify(name: str = "Brand", domain: str = "brand.example.com") -> NewSource:
    return NewSource(kind="shopify", name=name, domain=domain)


def test_normalizes_domain() -> None:
    assert NewSource(kind="shopify", name="Brand", domain=" https://WWW.Brand.Example.com/shop ").domain == (
        "brand.example.com"
    )


@pytest.mark.parametrize(
    ("fields", "message"),
    [
        ({"kind": "shopify", "name": "  ", "domain": "brand.example.com"}, "Name is required"),
        ({"kind": "shopify", "name": "Brand", "domain": "brand"}, "Domain must look like brand.com"),
        ({"kind": "affiliate", "name": "Brand", "domain": "brand.example.com"}, "needs a feed URL"),
        (
            {"kind": "affiliate", "name": "Brand", "domain": "brand.example.com", "feed_url": "ftp://x"},
            "must start with http",
        ),
    ],
)
def test_rejects_invalid_sources(fields: dict[str, str], message: str) -> None:
    with pytest.raises(ValidationError, match=message):
        NewSource.model_validate(fields)


def test_blank_optional_fields_become_null() -> None:
    source = NewSource(kind="shopify", name="Brand", domain="brand.example.com", feed_url=" ", permission_note="")

    assert source.feed_url is None
    assert source.permission_note is None


def test_adds_and_lists_sources_by_name(db: Connection) -> None:
    sources.add_source(db, _shopify("zeta"))
    added = sources.add_source(
        db,
        NewSource(
            kind="affiliate",
            name="Alpha",
            domain="alpha.example.com",
            feed_url="https://feeds.example.com/alpha.csv",
            permission_note="Emailed the founder",
        ),
    )

    assert added.status == "active"
    assert added.last_import_at is None
    assert [s.name for s in sources.list_sources(db)] == ["Alpha", "zeta"]
    assert sources.list_sources(db)[0] == added


def test_pauses_and_resumes(db: Connection) -> None:
    source = sources.add_source(db, _shopify())

    sources.set_status(db, source.id, "paused")
    assert sources.list_sources(db)[0].status == "paused"

    sources.set_status(db, source.id, "active")
    assert sources.list_sources(db)[0].status == "active"


def test_sets_and_clears_permission_note(db: Connection) -> None:
    source = sources.add_source(db, _shopify())

    sources.set_permission_note(db, source.id, "  Written OK from the brand  ")
    assert sources.list_sources(db)[0].permission_note == "Written OK from the brand"

    sources.set_permission_note(db, source.id, " ")
    assert sources.list_sources(db)[0].permission_note is None


def test_unknown_source_is_an_error(db: Connection) -> None:
    with pytest.raises(SourceNotFoundError):
        sources.set_status(db, uuid7(), "paused")
    with pytest.raises(SourceNotFoundError):
        sources.set_permission_note(db, uuid7(), "note")
    with pytest.raises(SourceNotFoundError):
        sources.import_now(db, uuid7())


def test_import_now_enqueues_one_job_per_source(db: Connection) -> None:
    first = sources.add_source(db, _shopify("First"))
    second = sources.add_source(db, _shopify("Second", "second.example.com"))

    job_id = sources.import_now(db, first.id)

    assert job_id is not None
    assert sources.import_now(db, first.id) is None
    assert sources.import_now(db, second.id) is not None
    row = db.execute("select kind, payload, status from jobs where id = %s", (job_id,)).fetchone()
    assert row == ("import_source", {"source_id": str(first.id)}, "queued")
    assert sources.pending_imports(db) == {first.id, second.id}


def test_import_now_again_after_the_last_one_finished(db: Connection) -> None:
    source = sources.add_source(db, _shopify())
    job_id = sources.import_now(db, source.id)
    db.execute("update jobs set status = 'done' where id = %s", (job_id,))

    assert sources.pending_imports(db) == set()
    assert sources.import_now(db, source.id) is not None


def test_paused_source_cannot_import(db: Connection) -> None:
    source = sources.add_source(db, _shopify())
    sources.set_status(db, source.id, "paused")

    with pytest.raises(SourcePausedError):
        sources.import_now(db, source.id)
    assert db.execute("select count(*) from jobs").fetchone() == (0,)


def test_refuses_a_second_source_with_the_same_domain(db: Connection) -> None:
    sources.add_source(db, _shopify("First"))

    with pytest.raises(SourceExistsError):
        sources.add_source(db, NewSource(kind="shopify", name="Second", domain="https://www.BRAND.example.com/"))
    with pytest.raises(UniqueViolation):
        db.execute("insert into sources (kind, name, domain) values ('shopify', 'Raw', 'Brand.Example.com')")
    assert [s.name for s in sources.list_sources(db)] == ["First"]
