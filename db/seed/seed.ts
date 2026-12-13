import { readFile } from "node:fs/promises";
import type pg from "pg";
import { type CopyReport, copyCatalog } from "./catalog.js";

/** Where the seeded catalog came from. */
export type CatalogOrigin = "copied" | "fixtures" | "existing";

/** What {@link seed} did. */
export interface SeedReport {
  /** `copied` from the catalog source, `fixtures` when no catalog rows were available, or `existing` rows kept. */
  catalog: CatalogOrigin;
  /** Rows inserted per catalog table, or `null` when there was no catalog source. */
  copied: CopyReport | null;
  /** Row counts after seeding, per seeded table. */
  counts: Record<string, number>;
}

const reportedTables = ["sources", "labels", "products", "product_labels", "profiles", "friendships", "friend_requests", "boards", "tags", "board_items"];

async function fixture(name: string): Promise<string> {
  return readFile(new URL(`fixtures/${name}.sql`, import.meta.url), "utf8");
}

async function productCount(client: pg.ClientBase): Promise<number> {
  const result = await client.query<{ count: number }>("select count(*)::int as count from products");
  return result.rows[0]?.count ?? 0;
}

/**
 * Seeds a migrated database in one transaction: copies the catalog from `catalogSource` when given,
 * falls back to fixture catalog rows when the database still has no products, then adds fixture
 * users, friendships, boards and Tags. Safe to run on every deploy: existing rows are kept.
 *
 * @param target - A connection to the database to seed.
 * @param catalogSource - A connection to copy catalog tables from, usually production.
 * @returns What was seeded.
 */
export async function seed(target: pg.ClientBase, catalogSource?: pg.ClientBase): Promise<SeedReport> {
  await target.query("begin");
  try {
    const copied = catalogSource ? await copyCatalog(catalogSource, target) : null;
    let catalog: CatalogOrigin = copied && copied.products > 0 ? "copied" : "existing";
    if ((await productCount(target)) === 0) {
      await target.query(await fixture("catalog"));
      catalog = "fixtures";
    }
    await target.query(await fixture("users"));
    const counts: Record<string, number> = {};
    for (const table of reportedTables) {
      const result = await target.query<{ count: number }>(`select count(*)::int as count from ${target.escapeIdentifier(table)}`);
      counts[table] = result.rows[0]?.count ?? 0;
    }
    await target.query("commit");
    return { catalog, copied, counts };
  } catch (error) {
    await target.query("rollback");
    throw error;
  }
}
