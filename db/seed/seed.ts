import { readFile } from "node:fs/promises";
import type pg from "pg";
import { loadCatalogCopy } from "./catalog.js";
import { LabelIdConflictError, syncLabels } from "./labels.js";

/** Where the seeded catalog came from. */
export type CatalogOrigin = "copied" | "fixtures" | "existing";

/** What {@link seed} did. */
export interface SeedReport {
  /** `copied` from the catalog copy, `fixtures` when there were no products at all, or `existing` rows kept. */
  catalog: CatalogOrigin;
  /** Why the catalog copy didn't load, or `null` when it loaded or none was given. */
  copyError: Error | null;
  /** Whether the fixture people were added. They are left out once anyone else has signed in. */
  people: boolean;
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

async function exists(client: pg.ClientBase, query: string, values: unknown[] = []) {
  const result = await client.query<{ found: boolean }>(
    `select exists (${query}) as found`,
    values,
  );
  return result.rows[0]?.found ?? false;
}

/** The database has import history, as production does, so the seed must not touch it. */
export class ImportHistoryError extends Error {}

async function refuseImportHistory(client: pg.ClientBase): Promise<void> {
  if (await exists(client, "select from import_runs"))
    throw new ImportHistoryError(
      "refusing to seed: the database has import history, as production does. " +
        "If it is your own local database, reset it (see db/seed/README.md)",
    );
}

async function tryLoadCopy(target: pg.ClientBase, copy: Buffer): Promise<Error | null> {
  await target.query("savepoint catalog_copy");
  try {
    await loadCatalogCopy(target, copy);
    await syncLabels(target);
    return null;
  } catch (error) {
    await target.query("rollback to savepoint catalog_copy");
    if (error instanceof LabelIdConflictError)
      return new Error(`production's labels disagree with labels.yaml: ${error.described}`);
    return error instanceof Error ? error : new Error(String(error));
  }
}

async function productCount(client: pg.ClientBase): Promise<number> {
  const result = await client.query<{ count: number }>(
    "select count(*)::int as count from products",
  );
  return result.rows[0]?.count ?? 0;
}

/**
 * Seeds a migrated database in one transaction: loads the catalog copy when given, writes the pipeline's
 * `labels.yaml` over the copied labels, falls back to fixture catalog rows when the database still has no products, then adds fixture users, friendships, boards
 * and Tags unless anyone else has signed in. Safe to rerun: people, Tags and boards are kept. A copy that
 * doesn't load is reported, and everything else is still seeded.
 *
 * @param target - A connection to the database to seed.
 * @param copy - The catalog copy, as `downloadCatalogCopy` returns it.
 * @returns What was seeded.
 * @throws ImportHistoryError when the database has import history, as production does; nothing is written then.
 */
export async function seed(target: pg.ClientBase, copy?: Buffer | null): Promise<SeedReport> {
  await target.query("begin");
  try {
    await refuseImportHistory(target);
    const copyError = copy ? await tryLoadCopy(target, copy) : null;
    let catalog: CatalogOrigin = copy && !copyError ? "copied" : "existing";
    if (!copy || copyError) await syncLabels(target);
    if ((await productCount(target)) === 0) {
      await target.query(await fixture("catalog"));
      catalog = "fixtures";
    }
    const people = !(await exists(target, 'select from "user" where "id" <> all ($1::uuid[])', [
      fixtureUserIds,
    ]));
    if (people) await target.query(await fixture("users"));
    const counts: Record<string, number> = {};
    for (const table of reportedTables) {
      const result = await target.query<{ count: number }>(
        `select count(*)::int as count from ${target.escapeIdentifier(table)}`,
      );
      counts[table] = result.rows[0]?.count ?? 0;
    }
    await target.query("commit");
    return { catalog, copyError, people, counts };
  } catch (error) {
    await target.query("rollback");
    throw error;
  }
}
