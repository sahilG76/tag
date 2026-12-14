import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { migratedDatabase, type ScratchDatabase } from "./databases.js";

describe("profiles.username", () => {
  let database: ScratchDatabase;

  beforeAll(async () => {
    database = await migratedDatabase();
  });

  afterAll(async () => {
    await database?.drop();
  });

  const insert = (username: string) =>
    database.client.query(
      "insert into profiles (user_id, username, name) values (uuidv7(), $1, 'Test')",
      [username],
    );

  it("accepts lowercase letters, digits, dots and underscores", async () => {
    await expect(insert("ava.k_2")).resolves.toBeDefined();
  });

  it.each(["Ava", "AVA", "ab", "a".repeat(21), "ava-k"])("rejects %s", async (username) => {
    await expect(insert(username)).rejects.toThrow(/profiles_username_check/);
  });
});
