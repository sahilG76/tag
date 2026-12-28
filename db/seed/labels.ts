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
export class LabelIdConflictError extends Error {
  /**
   * @param described - Which labels disagree, and how.
   */
  constructor(readonly described: string) {
    super(
      `refusing to seed: label ids and slugs disagree with labels.yaml (${described}). ` +
        "The database was seeded before labels had fixed ids: reset it (drop it, migrate, then seed; see db/seed/README.md).",
    );
  }
}

/**
 * Writes the pipeline's `labels.yaml` to the database, as its `sync_labels` job does. Labels are matched by id:
 * new ones are inserted as `visible`, and existing ones take the file's name, kind and definition and keep their
 * status. `onboarding_labels` is replaced by the file's order (styles, then categories), keeping only visible
 * labels not marked `onboarding: false`. The caller owns the transaction.
 *
 * @param client - A connection to the database to write to.
 * @throws LabelIdConflictError when a label's id or slug in the database pairs differently from `labels.yaml`,
 *   as in databases seeded before labels had fixed ids. Nothing is written then; reset that database.
 */
export async function syncLabels(client: pg.ClientBase): Promise<void> {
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
    throw new LabelIdConflictError(described);
  }
  await client.query(
    `insert into labels (id, slug, name, kind, definition, status)
     select id, slug, name, kind, definition, 'visible'
     from jsonb_to_recordset($1::jsonb) as r (id uuid, slug text, name text, kind text, definition text)
     on conflict (id) do update
       set name = excluded.name, kind = excluded.kind, definition = excluded.definition
       where (labels.name, labels.kind, labels.definition)
         is distinct from (excluded.name, excluded.kind, excluded.definition)`,
    [JSON.stringify(rows)],
  );
  await client.query("delete from onboarding_labels");
  await client.query(
    `insert into onboarding_labels (position, label_id)
     select row_number() over (order by r.position), l.id
     from jsonb_to_recordset($1::jsonb) as r (position int, id uuid, onboarding boolean)
     join labels l on l.id = r.id and l.status = 'visible'
     where r.onboarding`,
    [JSON.stringify(rows)],
  );
}
