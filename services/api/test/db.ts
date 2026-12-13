import { createDb } from "../src/db.js";
import { loadEnv } from "../src/env.js";

export function testDb() {
  return createDb(loadEnv(process.env).DATABASE_URL);
}
