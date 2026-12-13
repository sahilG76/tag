import { afterAll, describe, expect, it } from "vitest";
import { createApp } from "../src/app.js";
import { createDb } from "../src/db.js";
import { startBlackhole } from "./blackhole.js";
import { testDb } from "./db.js";

describe("GET /v1/health", () => {
  const db = testDb();
  const unreachableDb = createDb("postgres://localhost:1/unreachable");

  afterAll(async () => {
    await db.destroy();
    await unreachableDb.destroy();
  });

  it("answers 200 when Postgres answers", async () => {
    const app = createApp({ db, minAppVersion: "0.0.0" });

    const res = await app.request("/v1/health");

    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ status: "ok", db: "ok" });
  });

  it("answers 503 when Postgres is unreachable", async () => {
    const app = createApp({ db: unreachableDb, minAppVersion: "0.0.0" });

    const res = await app.request("/v1/health");

    expect(res.status).toBe(503);
    expect(await res.json()).toEqual({ status: "degraded", db: "error" });
  });

  it("answers 503 instead of hanging when Postgres never responds", async () => {
    const blackhole = await startBlackhole();
    const silentDb = createDb(blackhole.url, { connectMs: 200, queryMs: 200 });
    const app = createApp({ db: silentDb, minAppVersion: "0.0.0" });

    const res = await app.request("/v1/health");

    expect(res.status).toBe(503);
    await silentDb.destroy();
    await blackhole.close();
  }, 2000);
});
