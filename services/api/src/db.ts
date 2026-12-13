import {
  DummyDriver,
  Kysely,
  PostgresAdapter,
  PostgresDialect,
  PostgresIntrospector,
  PostgresQueryCompiler,
} from "kysely";
import pg from "pg";

/** Database schema as seen by Kysely. Tables are added as migrations land. */
export type Database = Record<string, never>;

/** The Kysely handle the API uses for every query. */
export type Db = Kysely<Database>;

/**
 * Creates a Kysely instance backed by a `pg` connection pool.
 *
 * @param connectionString - A Postgres connection URL.
 * @returns A Kysely instance; call `destroy()` to close its pool.
 */
export function createDb(connectionString: string): Db {
  return new Kysely<Database>({
    dialect: new PostgresDialect({ pool: new pg.Pool({ connectionString }) }),
  });
}

/**
 * Creates a Kysely instance that compiles Postgres queries but never connects.
 * Used where the app must be built without a database, such as OpenAPI generation.
 *
 * @returns A Kysely instance with no connection.
 */
export function createOfflineDb(): Db {
  return new Kysely<Database>({
    dialect: {
      createAdapter: () => new PostgresAdapter(),
      createDriver: () => new DummyDriver(),
      createIntrospector: (db) => new PostgresIntrospector(db),
      createQueryCompiler: () => new PostgresQueryCompiler(),
    },
  });
}
