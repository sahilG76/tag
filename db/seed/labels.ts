import { readFile } from "node:fs/promises";
import type pg from "pg";
import { parse } from "yaml";

/** The pipeline's label list, the one source for every label's slug, name, kind and definition. */
export const labelsFile = new URL(
  "../../services/pipeline/src/tag_pipeline/labels.yaml",
  import.meta.url,
);

interface LabelEntry {
  id: string;
  slug: string;
  name: string;
  definition: string;
  onboarding?: boolean;
}

interface LabelFile {
  styles: LabelEntry[];
  categories: LabelEntry[];
}

/** A label in the database pairs its id or slug differently from `labels.yaml`. */
export class LabelIdConflictError extends Error {}

/** What {@link insertLabels} wrote. */
export interface LabelReport {
  /** Labels inserted; labels whose id already exists are kept as they are. */
  labels: number;
  /** Rows inserted into `onboarding_labels`: the whole list when it was empty, otherwise 0. */
  onboarding: number;
}

/**
 * Inserts the labels in the pipeline's `labels.yaml` that the database lacks, as `visible` with the file's fixed
 * ids (the same in every database, so catalog copies line up), and fills an empty `onboarding_labels` in the
 * file's order (styles, then categories), leaving out labels marked `onboarding: false`. Existing rows are kept.
 * The caller owns the transaction.
 *
 * @param client - A connection to the database to fill.
 * @returns What was inserted.
 * @throws LabelIdConflictError when a label's id or slug in the database pairs differently from `labels.yaml`,
 *   as in databases seeded before labels had fixed ids. Nothing is inserted then; reset that database.
 */
export async function insertLabels(client: pg.ClientBase): Promise<LabelReport> {
  const file = parse(await readFile(labelsFile, "utf8")) as LabelFile;
  const rows = [
    ...file.styles.map((label) => ({ ...label, kind: "style" })),
    ...file.categories.map((label) => ({ ...label, kind: "category" })),
  ].map((label, index) => ({
    ...label,
    onboarding: label.onboarding ?? true,
    position: index + 1,
  }));
  const conflicts = await client.query<{
    db_id: string;
    db_slug: string;
    file_id: string;
    file_slug: string;
  }>(
    `select l.id as db_id, l.slug as db_slug, r.id as file_id, r.slug as file_slug
     from jsonb_to_recordset($1::jsonb) as r (id uuid, slug text)
     join labels l on (l.id = r.id) <> (l.slug = r.slug)
     order by r.slug`,
    [JSON.stringify(rows)],
  );
  if (conflicts.rows.length > 0) {
    const described = conflicts.rows
      .map(
        (row) =>
          `labels.yaml has ${row.file_slug} as ${row.file_id}, the database has ${row.db_slug} as ${row.db_id}`,
      )
      .join("; ");
    throw new LabelIdConflictError(
      `refusing to seed: label ids and slugs disagree with labels.yaml (${described}). ` +
        "The database was seeded before labels had fixed ids: reset it (drop it, migrate, then seed; see db/seed/README.md).",
    );
  }
  const labels = await client.query(
    `insert into labels (id, slug, name, kind, definition, status)
     select id, slug, name, kind, definition, 'visible'
     from jsonb_to_recordset($1::jsonb) as r (id uuid, slug text, name text, kind text, definition text)
     on conflict (id) do nothing`,
    [JSON.stringify(rows)],
  );
  const onboarding = await client.query(
    `insert into onboarding_labels (position, label_id)
     select row_number() over (order by r.position), l.id
     from jsonb_to_recordset($1::jsonb) as r (position int, id uuid, onboarding boolean)
     join labels l on l.id = r.id and l.status = 'visible'
     where r.onboarding and not exists (select 1 from onboarding_labels)`,
    [JSON.stringify(rows)],
  );
  return { labels: labels.rowCount ?? 0, onboarding: onboarding.rowCount ?? 0 };
}
