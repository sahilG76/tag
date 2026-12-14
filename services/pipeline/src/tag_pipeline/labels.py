"""The fixed label list in `labels.yaml`: loading it and syncing it into `labels` and `onboarding_labels`."""

from dataclasses import dataclass
from importlib.resources import files
from typing import Literal
from uuid import UUID

import yaml
from psycopg import Connection
from psycopg.types.json import Jsonb
from pydantic import BaseModel, ConfigDict, Field, model_validator

from tag_pipeline.jobs import PermanentJobError

LABELS_FILE = files("tag_pipeline") / "labels.yaml"


class LabelSpec(BaseModel):
    """One label as written in `labels.yaml`.

    Attributes:
        id: The label's id in every database, generated once (UUIDv7) and never changed or reused.
        slug: Stable key, lower case words joined by `-`. Paired with `id` for good.
        name: Name shown to people, exactly as designed.
        definition: One or two sentences for the labeling model: what it looks like, what it excludes.
        onboarding: Whether onboarding offers it. False for labels used only in labeling and ranking.
    """

    model_config = ConfigDict(extra="forbid", frozen=True)

    id: UUID
    slug: str = Field(pattern=r"^[a-z0-9]+(-[a-z0-9]+)*$")
    name: str = Field(min_length=1)
    definition: str = Field(min_length=1)
    onboarding: bool = True

    @model_validator(mode="after")
    def _uuid7(self) -> LabelSpec:
        if self.id.version != 7:
            raise ValueError(f"label {self.slug} id must be a UUIDv7")
        return self


class LabelList(BaseModel):
    """Every label in `labels.yaml`, in onboarding order: styles first, then categories.

    Labels with `onboarding: false` keep their place in the file but are left out of the onboarding list.
    """

    model_config = ConfigDict(extra="forbid", frozen=True)

    styles: tuple[LabelSpec, ...]
    categories: tuple[LabelSpec, ...]

    @model_validator(mode="after")
    def _unique(self) -> LabelList:
        for field in ("id", "slug", "name"):
            values = [str(getattr(label, field)) for label in self.styles + self.categories]
            duplicates = sorted({value for value in values if values.count(value) > 1})
            if duplicates:
                raise ValueError(f"duplicate label {field}s: {', '.join(duplicates)}")
        return self

    def ordered(self) -> list[tuple[Literal["style", "category"], LabelSpec]]:
        """Every label with its kind, in file order."""
        return [("style", label) for label in self.styles] + [("category", label) for label in self.categories]


class LabelIdConflict(PermanentJobError):
    """The database pairs a label id or slug from the file with a different slug or id. Retrying cannot fix it."""


@dataclass(frozen=True)
class SyncReport:
    """What `sync` changed.

    Attributes:
        inserted: Labels added.
        updated: Existing labels whose name, kind or definition changed.
        onboarding: Labels now in the onboarding list.
    """

    inserted: int
    updated: int
    onboarding: int


def load(text: str | None = None) -> LabelList:
    """Parse and validate the label list.

    Args:
        text: YAML to parse, `labels.yaml` when omitted.

    Returns:
        The validated list.

    Raises:
        pydantic.ValidationError: The YAML does not match the label list's shape.
    """
    return LabelList.model_validate(yaml.safe_load(LABELS_FILE.read_text() if text is None else text))


def sync(conn: Connection, labels: LabelList) -> SyncReport:
    """Write the label list to the database in one transaction.

    Labels are matched by id. New ones are inserted as `visible`. Existing ones take the file's name, kind
    and definition and keep their status. `onboarding_labels` is replaced by the file's order, keeping only
    labels marked for onboarding that are `visible`.

    Args:
        conn: Database connection.
        labels: The label list to write.

    Returns:
        Counts of what changed.

    Raises:
        LabelIdConflict: A row in the database has a file id with another slug, or a file slug with another id.
            Nothing is written.
    """
    rows = Jsonb(
        [
            {
                "position": position,
                "id": str(label.id),
                "slug": label.slug,
                "name": label.name,
                "kind": kind,
                "definition": label.definition,
                "onboarding": label.onboarding,
            }
            for position, (kind, label) in enumerate(labels.ordered(), start=1)
        ]
    )
    with conn.transaction():
        conn.execute("lock table labels in share row exclusive mode")
        conflicts = conn.execute(
            """
            select l.id, l.slug, r.id, r.slug
            from jsonb_to_recordset(%s) as r (id uuid, slug text)
            join labels l on (l.id = r.id) <> (l.slug = r.slug)
            order by r.slug
            """,
            (rows,),
        ).fetchall()
        if conflicts:
            described = "; ".join(
                f"file has {file_slug} as {file_id}, database has {db_slug} as {db_id}"
                for db_id, db_slug, file_id, file_slug in conflicts
            )
            raise LabelIdConflict(f"label ids and slugs disagree with the database: {described}")
        changed = conn.execute(
            """
            with incoming as (
              select * from jsonb_to_recordset(%s) as r (id uuid, slug text, name text, kind text, definition text)
            ),
            upserted as (
              insert into labels (id, slug, name, kind, definition, status)
              select id, slug, name, kind, definition, 'visible' from incoming
              on conflict (id) do update
                set name = excluded.name, kind = excluded.kind, definition = excluded.definition
                where (labels.name, labels.kind, labels.definition)
                  is distinct from (excluded.name, excluded.kind, excluded.definition)
              returning xmax = 0 as inserted
            )
            select count(*) filter (where inserted), count(*) filter (where not inserted) from upserted
            """,
            (rows,),
        ).fetchone()
        assert changed is not None
        conn.execute("delete from onboarding_labels")
        onboarding = conn.execute(
            """
            insert into onboarding_labels (position, label_id)
            select row_number() over (order by r.position), l.id
            from jsonb_to_recordset(%s) as r (position int, id uuid, onboarding boolean)
            join labels l on l.id = r.id and l.status = 'visible'
            where r.onboarding
            """,
            (rows,),
        )
    return SyncReport(inserted=changed[0], updated=changed[1], onboarding=onboarding.rowcount)
