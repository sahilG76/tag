"""The fixed label list in `labels.yaml`: loading it and syncing it into `labels` and `onboarding_labels`."""

from dataclasses import dataclass
from importlib.resources import files
from typing import Literal

import yaml
from psycopg import Connection
from psycopg.types.json import Jsonb
from pydantic import BaseModel, ConfigDict, Field, model_validator

LABELS_FILE = files("tag_pipeline") / "labels.yaml"


class LabelSpec(BaseModel):
    """One label as written in `labels.yaml`.

    Attributes:
        slug: Stable key, lower case words joined by `-`.
        name: Name shown to people, exactly as designed.
        definition: One or two sentences for the labeling model: what it looks like, what it excludes.
    """

    model_config = ConfigDict(extra="forbid", frozen=True)

    slug: str = Field(pattern=r"^[a-z0-9]+(-[a-z0-9]+)*$")
    name: str = Field(min_length=1)
    definition: str = Field(min_length=1)


class LabelList(BaseModel):
    """Every label in `labels.yaml`, in onboarding order: styles first, then categories."""

    model_config = ConfigDict(extra="forbid", frozen=True)

    styles: tuple[LabelSpec, ...]
    categories: tuple[LabelSpec, ...]

    @model_validator(mode="after")
    def _unique(self) -> LabelList:
        for field in ("slug", "name"):
            values = [getattr(label, field) for label in self.styles + self.categories]
            duplicates = sorted({value for value in values if values.count(value) > 1})
            if duplicates:
                raise ValueError(f"duplicate label {field}s: {', '.join(duplicates)}")
        return self

    def ordered(self) -> list[tuple[Literal["style", "category"], LabelSpec]]:
        """Every label with its kind, in onboarding order."""
        return [("style", label) for label in self.styles] + [("category", label) for label in self.categories]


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

    New labels are inserted as `visible`. Existing labels, matched by slug, take the file's name, kind and
    definition and keep their status. `onboarding_labels` is replaced by the file's order, keeping only
    labels that are `visible`.

    Args:
        conn: Database connection.
        labels: The label list to write.

    Returns:
        Counts of what changed.
    """
    rows = [
        {"position": position, "slug": label.slug, "name": label.name, "kind": kind, "definition": label.definition}
        for position, (kind, label) in enumerate(labels.ordered(), start=1)
    ]
    with conn.transaction():
        changed = conn.execute(
            """
            with incoming as (
              select * from jsonb_to_recordset(%s) as r (slug text, name text, kind text, definition text)
            ),
            upserted as (
              insert into labels (slug, name, kind, definition, status)
              select slug, name, kind, definition, 'visible' from incoming
              on conflict (slug) do update
                set name = excluded.name, kind = excluded.kind, definition = excluded.definition
                where (labels.name, labels.kind, labels.definition)
                  is distinct from (excluded.name, excluded.kind, excluded.definition)
              returning xmax = 0 as inserted
            )
            select count(*) filter (where inserted), count(*) filter (where not inserted) from upserted
            """,
            (Jsonb(rows),),
        ).fetchone()
        assert changed is not None
        conn.execute("delete from onboarding_labels")
        onboarding = conn.execute(
            """
            insert into onboarding_labels (position, label_id)
            select row_number() over (order by r.position), l.id
            from jsonb_to_recordset(%s) as r (position int, slug text)
            join labels l on l.slug = r.slug and l.status = 'visible'
            """,
            (Jsonb(rows),),
        )
    return SyncReport(inserted=changed[0], updated=changed[1], onboarding=onboarding.rowcount)
