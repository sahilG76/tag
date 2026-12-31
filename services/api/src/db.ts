import {
  DummyDriver,
  Kysely,
  PostgresAdapter,
  PostgresDialect,
  PostgresIntrospector,
  PostgresQueryCompiler,
} from "kysely";
import pg from "pg";
import type { ProductImages, Products, Database as Schema, Sources } from "./schema.js";

type HiddenWithBrand = "url" | "image_key" | "image_w" | "image_h" | "blurhash";

type SharedWithProducts =
  | "id"
  | "title"
  | "brand"
  | "store_name"
  | "handle"
  | "price_cents"
  | "currency"
  | "department"
  | "fit_note"
  | "colors"
  | "label_ids"
  | "first_seen_at"
  | "refreshed_at"
  | "search"
  | "search_text"
  | "availability"
  | "listed";

/**
 * A product as the app may show it, from the `catalog_products` view. While its brand is hidden it
 * is unlisted and unavailable, with no photo and no store URL.
 */
export type CatalogProducts = Pick<Products, SharedWithProducts> & {
  [Column in HiddenWithBrand]: Products[Column] | null;
} & {
  source_kind: Sources["kind"];
  /** Whether the product's brand is hidden from the whole app. */
  brand_hidden: boolean;
  /** Whether search and Explore may show it: listed, available and with its main photo ready. */
  showable: boolean;
};

/**
 * The tables and views the API may query. Products are read only through `catalog_products` and
 * `catalog_product_images`, which apply hidden brands, so the tables under them are left out.
 */
export type Database = Omit<Schema, "products" | "product_images" | "sources"> & {
  catalog_products: CatalogProducts;
  catalog_product_images: ProductImages;
};

/** The Kysely handle the API uses for every query. */
export type Db = Kysely<Database>;

/** Limits on how long the pool waits for Postgres. */
export interface DbTimeouts {
  /** How long to wait for a new connection, in milliseconds. */
  connectMs: number;
  /** How long a single query may run, in milliseconds. */
  queryMs: number;
}

const defaultTimeouts: DbTimeouts = { connectMs: 3000, queryMs: 5000 };

/**
 * Creates a `pg` pool with connection and query timeouts that logs idle-client
 * errors instead of letting them crash the process.
 *
 * @param connectionString - A Postgres connection URL.
 * @param timeouts - Connection and query limits.
 * @returns The pool.
 */
export function createPool(
  connectionString: string,
  timeouts: DbTimeouts = defaultTimeouts,
): pg.Pool {
  const pool = new pg.Pool({
    connectionString,
    connectionTimeoutMillis: timeouts.connectMs,
    query_timeout: timeouts.queryMs,
    statement_timeout: timeouts.queryMs,
  });
  pool.on("error", (error) => {
    console.error("postgres idle client error", error);
  });
  return pool;
}

/**
 * Creates a Kysely instance backed by a `pg` connection pool.
 *
 * @param connectionString - A Postgres connection URL.
 * @param timeouts - Connection and query limits.
 * @returns A Kysely instance; call `destroy()` to close its pool.
 */
export function createDb(connectionString: string, timeouts: DbTimeouts = defaultTimeouts): Db {
  return new Kysely<Database>({
    dialect: new PostgresDialect({ pool: createPool(connectionString, timeouts) }),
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
