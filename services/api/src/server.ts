import { serve } from "@hono/node-server";
import { createApp } from "./app.js";
import { createDb } from "./db.js";
import { devRoutesEnabled, loadEnv } from "./env.js";

const env = loadEnv(process.env);
const db = createDb(env.DATABASE_URL);
const app = createApp({ db, minAppVersion: env.MIN_APP_VERSION, devRoutes: devRoutesEnabled(env) });

serve({ fetch: app.fetch, port: env.PORT }, (info) => {
  console.log(`api listening on :${info.port}`);
});
