import { serve } from "@hono/node-server";
import { createApp } from "./app.js";
import { createAuth, loadAuthConfig } from "./auth/auth.js";
import { loadAuthEnv } from "./auth/env.js";
import { createDb } from "./db.js";
import { devRoutesEnabled, loadEnv } from "./env.js";
import { loadBucketConfig, S3PhotoStore } from "./photos.js";
import { pipelineRefresher } from "./product-refresh.js";

const env = loadEnv(process.env);
const authConfig = loadAuthConfig(loadAuthEnv(process.env));
const db = createDb(env.DATABASE_URL);
const bucket = loadBucketConfig(process.env);
const app = createApp({
  db,
  auth: createAuth(db, authConfig),
  apple: authConfig.apple,
  webOrigins: authConfig.trustedOrigins,
  minAppVersion: env.MIN_APP_VERSION,
  devRoutes: devRoutesEnabled(env),
  photos: bucket ? new S3PhotoStore(bucket) : null,
  refreshProduct: env.PIPELINE_URL ? pipelineRefresher(env.PIPELINE_URL) : null,
});

serve({ fetch: app.fetch, port: env.PORT }, (info) => {
  console.log(`api listening on :${info.port}`);
});
