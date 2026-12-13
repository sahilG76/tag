import { sql } from "kysely";
import { afterAll, describe, expect, it, vi } from "vitest";
import { createDb, createPool } from "../src/db.js";
import { loadEnv } from "../src/env.js";

const databaseUrl = loadEnv(process.env).DATABASE_URL;

describe("createPool", () => {
  it("logs idle client errors instead of crashing", async () => {
    const pool = createPool(databaseUrl);
    const log = vi.spyOn(console, "error").mockImplementation(() => {});

    expect(() => pool.emit("error", new Error("ECONNRESET"))).not.toThrow();
    expect(log).toHaveBeenCalledWith("postgres idle client error", expect.any(Error));

    log.mockRestore();
    await pool.end();
  });
});

describe("createDb", () => {
  const db = createDb(databaseUrl, { connectMs: 1000, queryMs: 200 });

  afterAll(async () => {
    await db.destroy();
  });

  it("cancels a query that runs past the query timeout", async () => {
    await expect(sql`select pg_sleep(2)`.execute(db)).rejects.toThrow();
  });
});
