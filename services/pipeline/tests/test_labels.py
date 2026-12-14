import subprocess
from collections.abc import Iterator
from pathlib import Path
from uuid import UUID, uuid4, uuid7

import pytest
import yaml
from psycopg import Connection
from pydantic import ValidationError

from tag_pipeline import labels
from tag_pipeline.handlers import HANDLERS
from tag_pipeline.jobs import PermanentJobError, enqueue
from tag_pipeline.worker import run_once

DESIGNED_STYLES = [
    "Minimal", "Streetwear", "Vintage", "Workwear", "Quiet luxury", "Y2K", "Preppy", "Old money", "Athleisure",
    "Boho", "Tailored", "Gorpcore", "Scandi", "Parisian", "Coastal", "Cottagecore", "Grunge", "Punk", "Goth",
    "Skater", "Normcore", "Techwear", "Avant-garde", "Dark academia", "Western", "60s", "70s", "80s", "90s",
    "2000s", "Romantic", "Coquette", "Clean girl", "Sporty", "Utility", "Maximalist", "Eclectic", "Archive",
    "Japanese", "Mod", "Thrifted", "Designer", "Sustainable",
]  # fmt: skip
DESIGNED_CATEGORIES = ["Tops", "Bottoms", "Shoes", "Bags", "Jewelry", "Outerwear", "Home", "Beauty"]
LABELING_ONLY_CATEGORIES = ["Dresses", "Swim", "Underwear", "Accessories"]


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
    assert [label.name for label in label_list.categories] == DESIGNED_CATEGORIES + LABELING_ONLY_CATEGORIES
    assert [label.name for _, label in label_list.ordered() if not label.onboarding] == LABELING_ONLY_CATEGORIES


def test_every_definition_is_one_or_two_sentences() -> None:
    for _, label in labels.load().ordered():
        sentences = label.definition.count(". ") + 1
        assert label.definition.endswith("."), label.slug
        assert 1 <= sentences <= 2, label.slug


ID_A = "01a271f5-da85-75dd-a0ec-000000000001"
ID_B = "01a271f5-da85-75dd-a0ec-000000000002"


def test_load_rejects_duplicate_ids_and_slugs() -> None:
    same_id = f"""
styles:
  - {{id: {ID_A}, slug: minimal, name: Minimal, definition: A.}}
categories:
  - {{id: {ID_A}, slug: tops, name: Tops, definition: B.}}
"""
    same_slug = f"""
styles:
  - {{id: {ID_A}, slug: minimal, name: Minimal, definition: A.}}
categories:
  - {{id: {ID_B}, slug: minimal, name: Minimal too, definition: B.}}
"""
    with pytest.raises(ValidationError, match=f"duplicate label ids: {ID_A}"):
        labels.load(same_id)
    with pytest.raises(ValidationError, match="duplicate label slugs: minimal"):
        labels.load(same_slug)


def test_load_rejects_missing_or_non_v7_ids_unknown_keys_and_bad_slugs() -> None:
    for entry in (
        "{slug: minimal, name: Minimal, definition: A.}",
        f"{{id: {uuid4()}, slug: minimal, name: Minimal, definition: A.}}",
        f"{{id: {ID_A}, slug: minimal, name: Minimal, definition: A., status: hidden}}",
        f"{{id: {ID_A}, slug: Quiet Luxury, name: Quiet luxury, definition: A.}}",
    ):
        with pytest.raises(ValidationError):
            labels.load(f"styles: [{entry}]\ncategories: []")


def _committed_versions() -> list[tuple[str, str]]:
    path = Path(str(labels.LABELS_FILE))
    repo = path.parent
    shallow = subprocess.run(
        ["git", "rev-parse", "--is-shallow-repository"], cwd=repo, capture_output=True, text=True, check=True
    ).stdout.strip()
    assert shallow == "false", "labels.yaml history is shallow: check out with full history (fetch-depth: 0)"
    relative = subprocess.run(
        ["git", "ls-files", "--full-name", path.name], cwd=repo, capture_output=True, text=True, check=True
    ).stdout.strip()
    commits = subprocess.run(
        ["git", "log", "--format=%H", "--", path.name], cwd=repo, capture_output=True, text=True, check=True
    ).stdout.split()
    return [
        (
            commit,
            subprocess.run(["git", "show", f"{commit}:{relative}"], cwd=repo, capture_output=True, text=True).stdout,
        )
        for commit in commits
    ]


def test_ids_are_never_reused_across_committed_versions() -> None:
    current = {label.id: label.slug for _, label in labels.load().ordered()}
    slugs_by_id = dict(current)
    for commit, text in _committed_versions():
        document = yaml.safe_load(text) or {}
        for entry in [*document.get("styles", []), *document.get("categories", [])]:
            if "id" not in entry:
                continue
            label_id = UUID(entry["id"])
            assert slugs_by_id.setdefault(label_id, entry["slug"]) == entry["slug"], (
                f"{commit[:8]} pairs id {label_id} with {entry['slug']}, elsewhere {slugs_by_id[label_id]}"
            )
    ids_by_slug: dict[str, UUID] = {}
    for label_id, slug in slugs_by_id.items():
        assert ids_by_slug.setdefault(slug, label_id) == label_id, f"slug {slug} has had two ids"


def test_sync_inserts_every_label_visible_with_the_onboarding_order(db: Connection) -> None:
    report = labels.sync(db, labels.load())

    assert report == labels.SyncReport(inserted=55, updated=0, onboarding=51)
    rows = db.execute("select kind, status, count(*) from labels group by kind, status order by kind").fetchall()
    assert rows == [("category", "visible", 12), ("style", "visible", 43)]
    assert onboarding(db) == list(enumerate(DESIGNED_STYLES + DESIGNED_CATEGORIES, start=1))
    file_ids = {label.slug: label.id for _, label in labels.load().ordered()}
    assert dict(db.execute("select slug, id from labels").fetchall()) == file_ids


def test_sync_again_changes_nothing(db: Connection) -> None:
    labels.sync(db, labels.load())
    ids = db.execute("select slug, id from labels order by slug").fetchall()

    assert labels.sync(db, labels.load()) == labels.SyncReport(inserted=0, updated=0, onboarding=51)
    assert db.execute("select slug, id from labels order by slug").fetchall() == ids


def test_sync_updates_definitions_and_keeps_status(db: Connection) -> None:
    labels.sync(db, labels.load())
    db.execute("update labels set status = 'hidden' where slug = 'y2k'")
    edited = labels.load().model_copy(
        update={"styles": (labels.load().styles[0].model_copy(update={"definition": "Rewritten."}),)}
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


@pytest.mark.parametrize(
    ("row_id", "row_slug"),
    [(str(uuid7()), "minimal"), ("01a271f5-da85-75dd-a0ec-82e487872b5a", "old-minimal")],
    ids=["slug-with-another-id", "id-with-another-slug"],
)
def test_sync_refuses_an_id_or_slug_paired_differently_in_the_database(
    db: Connection, row_id: str, row_slug: str
) -> None:
    assert str(labels.load().styles[0].id) == "01a271f5-da85-75dd-a0ec-82e487872b5a"
    db.execute(
        "insert into labels (id, slug, name, kind, status) values (%s, %s, 'Old', 'style', 'visible')",
        (row_id, row_slug),
    )

    with pytest.raises(labels.LabelIdConflict, match="disagree with the database") as raised:
        labels.sync(db, labels.load())

    assert isinstance(raised.value, PermanentJobError)
    assert db.execute("select count(*) from labels").fetchone() == (1,)
