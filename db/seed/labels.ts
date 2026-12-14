import { readFile } from "node:fs/promises";
import type pg from "pg";
import { parse } from "yaml";

/** The pipeline's label list, the one source for every label's slug, name, kind and definition. */
export const labelsFile = new URL("../../services/pipeline/src/tag_pipeline/labels.yaml", import.meta.url);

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

/** What {@link insertLabels} wrote. */
export interface LabelReport {
  /** Labels inserted; labels whose id or slug already exists are kept as they are. */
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
 */
export async function insertLabels(client: pg.ClientBase): Promise<LabelReport> {
  const file = parse(await readFile(labelsFile, "utf8")) as LabelFile;
  const rows = [
    ...file.styles.map((label) => ({ ...label, kind: "style" })),
    ...file.categories.map((label) => ({ ...label, kind: "category" })),
  ].map((label, index) => ({ ...label, onboarding: label.onboarding ?? true, position: index + 1 }));
  const labels = await client.query(
    `insert into labels (id, slug, name, kind, definition, status)
     select id, slug, name, kind, definition, 'visible'
     from jsonb_to_recordset($1::jsonb) as r (id uuid, slug text, name text, kind text, definition text)
     on conflict do nothing`,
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
