from collections.abc import Iterator

import pytest
from psycopg import Connection
from pydantic import ValidationError

from tag_pipeline import labels
from tag_pipeline.handlers import HANDLERS
from tag_pipeline.jobs import enqueue
from tag_pipeline.worker import run_once

DESIGNED_STYLES = [
    "Minimal", "Streetwear", "Vintage", "Workwear", "Quiet luxury", "Y2K", "Preppy", "Old money", "Athleisure",
    "Boho", "Tailored", "Gorpcore", "Scandi", "Parisian", "Coastal", "Cottagecore", "Grunge", "Punk", "Goth",
    "Skater", "Normcore", "Techwear", "Avant-garde", "Dark academia", "Western", "60s", "70s", "80s", "90s",
    "2000s", "Romantic", "Coquette", "Clean girl", "Sporty", "Utility", "Maximalist", "Eclectic", "Archive",
    "Japanese", "Mod", "Thrifted", "Designer", "Sustainable",
]  # fmt: skip
DESIGNED_CATEGORIES = ["Tops", "Bottoms", "Shoes", "Bags", "Jewelry", "Outerwear", "Home", "Beauty"]


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    conn.execute("truncate labels cascade")
    yield conn


def onboarding(conn: Connection) -> list[tuple[int, str]]:
    return [
        (row[0], row[1])
        for row in conn.execute(
            "select o.position, l.name from onboarding_labels o join labels l on l.id = o.label_id order by o.position"
        )
    ]


def test_the_file_lists_the_designed_labels_in_order() -> None:
    label_list = labels.load()

    assert [label.name for label in label_list.styles] == DESIGNED_STYLES
    assert [label.name for label in label_list.categories] == DESIGNED_CATEGORIES


def test_every_definition_is_one_or_two_sentences() -> None:
    for _, label in labels.load().ordered():
        sentences = label.definition.count(". ") + 1
        assert label.definition.endswith("."), label.slug
        assert 1 <= sentences <= 2, label.slug


def test_load_rejects_duplicate_slugs() -> None:
    text = """
styles:
  - {slug: minimal, name: Minimal, definition: A.}
categories:
  - {slug: minimal, name: Minimal too, definition: B.}
"""
    with pytest.raises(ValidationError, match="duplicate label slugs: minimal"):
        labels.load(text)


def test_load_rejects_unknown_keys_and_bad_slugs() -> None:
    with pytest.raises(ValidationError):
        labels.load("styles: [{slug: minimal, name: Minimal, definition: A., status: hidden}]\ncategories: []")
    with pytest.raises(ValidationError):
        labels.load("styles: [{slug: Quiet Luxury, name: Quiet luxury, definition: A.}]\ncategories: []")


def test_sync_inserts_every_label_visible_with_the_onboarding_order(db: Connection) -> None:
    report = labels.sync(db, labels.load())

    assert report == labels.SyncReport(inserted=51, updated=0, onboarding=51)
    rows = db.execute("select kind, status, count(*) from labels group by kind, status order by kind").fetchall()
    assert rows == [("category", "visible", 8), ("style", "visible", 43)]
    assert onboarding(db) == list(enumerate(DESIGNED_STYLES + DESIGNED_CATEGORIES, start=1))


def test_sync_again_changes_nothing(db: Connection) -> None:
    labels.sync(db, labels.load())
    ids = db.execute("select slug, id from labels order by slug").fetchall()

    assert labels.sync(db, labels.load()) == labels.SyncReport(inserted=0, updated=0, onboarding=51)
    assert db.execute("select slug, id from labels order by slug").fetchall() == ids


def test_sync_updates_definitions_and_keeps_status(db: Connection) -> None:
    labels.sync(db, labels.load())
    db.execute("update labels set status = 'hidden' where slug = 'y2k'")
    edited = labels.load().model_copy(
        update={"styles": (labels.LabelSpec(slug="minimal", name="Minimal", definition="Rewritten."),)}
    )

    report = labels.sync(db, edited)

    assert report == labels.SyncReport(inserted=0, updated=1, onboarding=9)
    assert db.execute("select definition, status from labels where slug = 'minimal'").fetchone() == (
        "Rewritten.",
        "visible",
    )
    assert db.execute("select status from labels where slug = 'y2k'").fetchone() == ("hidden",)


def test_sync_leaves_hidden_labels_out_of_onboarding(db: Connection) -> None:
    labels.sync(db, labels.load())
    db.execute("update labels set status = 'hidden' where slug = 'streetwear'")

    labels.sync(db, labels.load())

    names = [name for _, name in onboarding(db)]
    assert "Streetwear" not in names
    assert names[:2] == ["Minimal", "Vintage"]
    assert [position for position, _ in onboarding(db)] == list(range(1, 51))


def test_the_worker_runs_sync_labels(db: Connection, lock_conn: Connection) -> None:
    enqueue(db, "sync_labels")

    assert run_once(db, lock_conn, HANDLERS)

    assert db.execute("select status from jobs").fetchone() == ("done",)
    assert db.execute("select count(*) from onboarding_labels").fetchone() == (51,)
