import { OpenAPIHono } from "@hono/zod-openapi";
import type { Db } from "./db.js";
import { appVersion } from "./middleware/app-version.js";
import { devProductRoutes } from "./routes/dev-products.js";
import { healthRoutes } from "./routes/health.js";
import { productRoutes } from "./routes/products.js";

/** Dependencies the API is built from. */
export interface AppDeps {
  db: Db;
  minAppVersion: string;
  /** Whether to mount developer-only routes such as `/v1/dev/products`, and `/v1/products/{id}` until sessions exist. */
  devRoutes: boolean;
}

/**
 * Builds the API application with every route mounted under `/v1`.
 *
 * @param deps - The database, the minimum accepted app version and whether to mount developer-only routes.
 * @returns The Hono app, ready to serve or to generate OpenAPI from.
 */
export function createApp({ db, minAppVersion, devRoutes }: AppDeps) {
  const v1 = new OpenAPIHono();
  v1.use("*", appVersion(minAppVersion));
  v1.route("/", healthRoutes(db));
  if (devRoutes) {
    v1.route("/", devProductRoutes(db));
    v1.route("/", productRoutes(db));
  }

  return new OpenAPIHono().route("/v1", v1);
}
