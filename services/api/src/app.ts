import { OpenAPIHono } from "@hono/zod-openapi";
import type { Db } from "./db.js";
import { appVersion } from "./middleware/app-version.js";
import { healthRoutes } from "./routes/health.js";

/** Dependencies the API is built from. */
export interface AppDeps {
  db: Db;
  minAppVersion: string;
}

/**
 * Builds the API application with every route mounted under `/v1`.
 *
 * @param deps - The database and the minimum accepted app version.
 * @returns The Hono app, ready to serve or to generate OpenAPI from.
 */
export function createApp({ db, minAppVersion }: AppDeps) {
  const v1 = new OpenAPIHono();
  v1.use("*", appVersion(minAppVersion));
  v1.route("/", healthRoutes(db));

  return new OpenAPIHono().route("/v1", v1);
}
