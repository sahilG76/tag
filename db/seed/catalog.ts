import type pg from "pg";

/**
 * The only tables the seed copies from production, in foreign-key order.
 * Public product data only: user tables and the pipeline's internal label queues are never copied.
 */
export const catalogTables = [
  "sources",
  "labels",
  "products",
  "product_images",
  "product_labels",
  "onboarding_labels",
] as const;

/** A table the seed may copy from production. */
export type CatalogTable = (typeof catalogTables)[number];

/** Rows inserted per catalog table by {@link copyCatalog}. */
export type CopyReport = Record<CatalogTable, number>;

const columnsQuery = `
  select a.attname as name
  from pg_attribute a
  where a.attrelid = $1::regclass and a.attnum > 0 and not a.attisdropped and a.attgenerated = ''
  order by a.attnum`;

const primaryKeyQuery = `
  select a.attname as name
  from pg_index i
  join pg_attribute a on a.attrelid = i.indrelid and a.attnum = any (i.indkey)
  where i.indrelid = $1::regclass and i.indisprimary
  order by array_position(i.indkey, a.attnum)`;

async function columnNames(client: pg.ClientBase, query: string, table: string): Promise<string[]> {
  return (await client.query<{ name: string }>(query, [table])).rows.map((row) => row.name);
}

async function copyTable(source: pg.ClientBase, target: pg.ClientBase, table: CatalogTable, batchSize: number): Promise<number> {
  const sourceColumns = new Set(await columnNames(source, columnsQuery, table));
  const columns = (await columnNames(target, columnsQuery, table)).filter((name) => sourceColumns.has(name));
  const orderBy = await columnNames(source, primaryKeyQuery, table);
  const list = columns.map((name) => target.escapeIdentifier(name)).join(", ");
  const order = orderBy.map((name) => source.escapeIdentifier(name)).join(", ");
  const name = target.escapeIdentifier(table);

  let inserted = 0;
  for (let offset = 0; ; offset += batchSize) {
    const batch = await source.query<{ rows: unknown[] }>(
      `select coalesce(json_agg(t), '[]'::json) as rows
       from (select ${list} from ${name} order by ${order} limit $1 offset $2) t`,
      [batchSize, offset],
    );
    const rows = batch.rows[0]?.rows ?? [];
    if (rows.length === 0) break;
    const result = await target.query(
      `insert into ${name} (${list})
       select ${list} from json_populate_recordset(null::${name}, $1::json)
       on conflict do nothing`,
      [JSON.stringify(rows)],
    );
    inserted += result.rowCount ?? 0;
    if (rows.length < batchSize) break;
  }
  return inserted;
}

/**
 * Copies every {@link catalogTables} table from `source` into `target`, reading one consistent snapshot.
 * Rows already in `target` are kept. Columns that exist on only one side are skipped, so a PR whose
 * migrations are ahead of production still copies. The caller owns `target`'s transaction.
 *
 * @param source - A connection to the database to copy from, usually production.
 * @param target - A connection to the database to copy into.
 * @param batchSize - Rows read and written per round trip.
 * @returns The number of rows inserted per table.
 */
export async function copyCatalog(source: pg.ClientBase, target: pg.ClientBase, batchSize = 1000): Promise<CopyReport> {
  const report = Object.fromEntries(catalogTables.map((table) => [table, 0])) as CopyReport;
  await source.query("begin transaction isolation level repeatable read read only");
  try {
    for (const table of catalogTables) report[table] = await copyTable(source, target, table, batchSize);
  } finally {
    await source.query("rollback");
  }
  return report;
}
