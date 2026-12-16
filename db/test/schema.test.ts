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
      `with created as (
         insert into "user" ("name", "email", "emailVerified")
         values ('Test', uuidv7() || '@schema-test.invalid', true) returning "id"
       )
       insert into profiles (user_id, username, name) select "id", $1, 'Test' from created`,
      [username],
    );

  it("accepts lowercase letters, digits, dots and underscores", async () => {
    await expect(insert("ava.k_2")).resolves.toBeDefined();
  });

  it.each(["Ava", "AVA", "ab", "a".repeat(21), "ava-k"])("rejects %s", async (username) => {
    await expect(insert(username)).rejects.toThrow(/profiles_username_check/);
  });
});
