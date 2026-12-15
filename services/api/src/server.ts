import { serve } from "@hono/node-server";
import { createApp } from "./app.js";
import { createAuth, loadAuthConfig } from "./auth/auth.js";
import { loadAuthEnv } from "./auth/env.js";
import { createDb } from "./db.js";
import { devRoutesEnabled, loadEnv } from "./env.js";

const env = loadEnv(process.env);
const authConfig = await loadAuthConfig(loadAuthEnv(process.env));
const db = createDb(env.DATABASE_URL);
const app = createApp({
  db,
  auth: createAuth(db, authConfig),
  apple: authConfig.apple,
  webOrigins: authConfig.trustedOrigins,
  minAppVersion: env.MIN_APP_VERSION,
  devRoutes: devRoutesEnabled(env),
});

serve({ fetch: app.fetch, port: env.PORT }, (info) => {
  console.log(`api listening on :${info.port}`);
});
