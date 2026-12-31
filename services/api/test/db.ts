import type { Kysely } from "kysely";
import { createDb, type Database, type Db } from "../src/db.js";
import { loadEnv } from "../src/env.js";
import type { Database as Schema } from "../src/schema.js";

/** What tests may query: everything the API can, plus the product tables it can't, for fixtures. */
export type TestDatabase = Database & Schema;

export function testDb(): Kysely<TestDatabase> {
  return createDb(loadEnv(process.env).DATABASE_URL) as unknown as Kysely<TestDatabase>;
}

/** The same connection, limited to what the API may query. */
export function asApi(db: Kysely<TestDatabase>): Db {
  return db as unknown as Db;
}
