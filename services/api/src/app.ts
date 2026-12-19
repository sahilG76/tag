import { OpenAPIHono } from "@hono/zod-openapi";
import { cors } from "hono/cors";
import { type AppleConfig, AUTH_BASE_PATH, type Auth } from "./auth/auth.js";
import type { Db } from "./db.js";
import { appVersion } from "./middleware/app-version.js";
import { BEARER_AUTH } from "./routes/define-route.js";
import { devProductRoutes } from "./routes/dev-products.js";
import { healthRoutes } from "./routes/health.js";
import { meRoutes } from "./routes/me.js";
import { outRoutes } from "./routes/out.js";
import { productRoutes } from "./routes/products.js";
import { tasteRoutes } from "./routes/taste.js";

/** Dependencies the API is built from. */
export interface AppDeps {
  db: Db;
  auth: Auth;
  /** Sign in with Apple settings, for storing Apple's refresh token. */
  apple: AppleConfig;
  /** Web origins allowed to call the API with cookies. */
  webOrigins: string[];
  minAppVersion: string;
  /** Whether to mount developer-only routes such as `/v1/dev/products`, and `/v1/products/{id}` until sessions exist. */
  devRoutes: boolean;
}

/**
 * Builds the API application: Better Auth under `/api/auth` and every other route under `/v1`.
 *
 * @param deps - The database, sign-in, allowed web origins, the minimum accepted app version and whether to mount developer-only routes.
 * @returns The Hono app, ready to serve or to generate OpenAPI from.
 */
export function createApp({ db, auth, apple, webOrigins, minAppVersion, devRoutes }: AppDeps) {
  const v1 = new OpenAPIHono();
  v1.openAPIRegistry.registerComponent("securitySchemes", BEARER_AUTH, {
    type: "http",
    scheme: "bearer",
    description:
      "The `set-auth-token` header from `POST /api/auth/sign-in/social`. Web sends the session cookie instead.",
  });
  v1.use("*", appVersion(minAppVersion));
  v1.route("/", healthRoutes(db));
  v1.route("/", meRoutes({ db, auth, apple }));
  v1.route("/", outRoutes({ db, auth }));
  v1.route("/", tasteRoutes({ db, auth }));
  if (devRoutes) {
    v1.route("/", devProductRoutes(db));
    v1.route("/", productRoutes(db));
  }

  const app = new OpenAPIHono();
  if (webOrigins.length > 0) {
    app.use(
      "*",
      cors({
        origin: webOrigins,
        credentials: true,
        allowHeaders: ["Content-Type", "Authorization", "X-App-Version"],
        exposeHeaders: ["set-auth-token"],
      }),
    );
  }
  app.on(["GET", "POST"], `${AUTH_BASE_PATH}/*`, (c) => auth.handler(c.req.raw));
  return app.route("/v1", v1);
}
