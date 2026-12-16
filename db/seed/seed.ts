import { readFile } from "node:fs/promises";
import type pg from "pg";
import { type CopyReport, copyCatalog } from "./catalog.js";
import { insertLabels } from "./labels.js";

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

/** The `user_id` of every fixture profile in `fixtures/users.sql`. */
export const fixtureUserIds = [
  "01900000-0000-7000-8000-00000000a001",
  "01900000-0000-7000-8000-00000000a002",
  "01900000-0000-7000-8000-00000000a003",
  "01900000-0000-7000-8000-00000000a004",
];

const reportedTables = [
  "sources",
  "labels",
  "onboarding_labels",
  "products",
  "product_labels",
  "profiles",
  "friendships",
  "friend_requests",
  "boards",
  "tags",
  "board_items",
];

async function fixture(name: string): Promise<string> {
  return readFile(new URL(`fixtures/${name}.sql`, import.meta.url), "utf8");
}

async function refuseRealUsers(client: pg.ClientBase): Promise<void> {
  const result = await client.query<{ count: number }>(
    'select count(*)::int as count from "user" where "id" <> all ($1::uuid[])',
    [fixtureUserIds],
  );
  const count = result.rows[0]?.count ?? 0;
  if (count > 0)
    throw new Error(`refusing to seed: the database has ${count} users the seed did not create`);
}

async function productCount(client: pg.ClientBase): Promise<number> {
  const result = await client.query<{ count: number }>(
    "select count(*)::int as count from products",
  );
  return result.rows[0]?.count ?? 0;
}

/**
 * Seeds a migrated database in one transaction: copies the catalog from `catalogSource` when given,
 * adds any labels from the pipeline's `labels.yaml` that are still missing (and the onboarding list when
 * it is empty), falls back to fixture catalog rows when the database still has no products, then adds
 * fixture users, friendships, boards and Tags. Safe to rerun: existing rows are kept.
 *
 * @param target - A connection to the database to seed.
 * @param catalogSource - A connection to copy catalog tables from, usually production.
 * @returns What was seeded.
 * @throws Error when the database has users other than the fixture ones, signed up or not; nothing is written then.
 */
export async function seed(
  target: pg.ClientBase,
  catalogSource?: pg.ClientBase,
): Promise<SeedReport> {
  await target.query("begin");
  try {
    await refuseRealUsers(target);
    const copied = catalogSource ? await copyCatalog(catalogSource, target) : null;
    let catalog: CatalogOrigin = copied && copied.products > 0 ? "copied" : "existing";
    await insertLabels(target);
    if ((await productCount(target)) === 0) {
      await target.query(await fixture("catalog"));
      catalog = "fixtures";
    }
    await target.query(await fixture("users"));
    const counts: Record<string, number> = {};
    for (const table of reportedTables) {
      const result = await target.query<{ count: number }>(
        `select count(*)::int as count from ${target.escapeIdentifier(table)}`,
      );
      counts[table] = result.rows[0]?.count ?? 0;
    }
    await target.query("commit");
    return { catalog, copied, counts };
  } catch (error) {
    await target.query("rollback");
    throw error;
  }
}
