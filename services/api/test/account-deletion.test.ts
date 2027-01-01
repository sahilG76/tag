import { createHash, randomUUID } from "node:crypto";
import { decodeJwt } from "jose";
import { sql } from "kysely";
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { revokeAppleRefreshToken } from "../src/auth/apple.js";
import {
  appleBundleId,
  appleServiceId,
  mockProviders,
  type ProviderMock,
  testApp,
} from "./auth.js";
import { testDb } from "./db.js";
import { FakePhotoStore } from "./photo-store.js";

const db = testDb();
let mock: ProviderMock;
const emails: string[] = [];
const sourceId = randomUUID();
const productIds = [randomUUID(), randomUUID()];
const labelId = randomUUID();

type App = ReturnType<typeof testApp>["app"];

interface Account {
  id: string;
  authorization: string;
}

function uniqueEmail(): string {
  const email = `deletion.${randomUUID()}@deletion-test.invalid`;
  emails.push(email);
  return email;
}

async function signIn(app: App, provider: "apple" | "google"): Promise<Account> {
  const sub = `${provider}-${randomUUID()}`;
  const token =
    provider === "apple"
      ? await mock.appleIdToken({ sub, email: uniqueEmail() })
      : await mock.googleIdToken({ sub, email: uniqueEmail() });
  const res = await app.request("/api/auth/sign-in/social", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ provider, idToken: { token } }),
  });
  expect(res.status).toBe(200);
  const { user } = (await res.json()) as { user: { id: string } };
  const authorization = `Bearer ${res.headers.get("set-auth-token")}`;

  if (provider === "apple") {
    mock.appleTokenResponse = {
      status: 200,
      body: {
        refresh_token: `apple-refresh-${user.id}`,
        id_token: await mock.appleIdToken({ sub }),
      },
    };
    const stored = await app.request("/v1/me/apple-authorization", {
      method: "POST",
      headers: { "content-type": "application/json", authorization },
      body: JSON.stringify({ authorizationCode: "apple-code" }),
    });
    expect(stored.status).toBe(204);
  }
  return { id: user.id, authorization };
}

function deleteMe(app: App, authorization?: string) {
  return app.request("/v1/me", {
    method: "DELETE",
    headers: authorization ? { authorization } : {},
  });
}

async function giveEverything(user: Account, friend: Account) {
  const username = `del${randomUUID().replace(/-/g, "").slice(0, 12)}`;
  await db
    .insertInto("profiles")
    .values({
      user_id: user.id,
      username,
      name: "Deleted Person",
      photo_key: `u/${user.id}/photo.jpg`,
    })
    .execute();
  await db
    .insertInto("phone_hashes")
    .values({
      user_id: user.id,
      hash: createHash("sha256").update(`+1555${randomUUID()}`).digest(),
    })
    .execute();
  const [userA, userB] = [user.id, friend.id].sort();
  await db
    .insertInto("friendships")
    .values({ user_a: userA ?? "", user_b: userB ?? "" })
    .execute();
  await db
    .insertInto("friend_requests")
    .values([
      { from_id: user.id, to_id: friend.id, status: "accepted" },
      { from_id: friend.id, to_id: user.id, status: "declined" },
    ])
    .execute();
  await db.insertInto("invites").values({ user_id: user.id, code: randomUUID() }).execute();
  await db
    .insertInto("push_tokens")
    .values({ token: `apns-${randomUUID()}`, user_id: user.id, env: "sandbox" })
    .execute();
  const tags = await db
    .insertInto("tags")
    .values(productIds.map((product_id) => ({ user_id: user.id, product_id, source: "explore" })))
    .returning("id")
    .execute();
  const board = await db
    .insertInto("boards")
    .values({ owner_id: user.id, name: "Desk", visibility: "friends", position: "a0" })
    .returning("id")
    .executeTakeFirstOrThrow();
  await db
    .insertInto("board_items")
    .values(
      tags.map((tag, index) => ({ board_id: board.id, tag_id: tag.id, position: `a${index}` })),
    )
    .execute();
  await db.insertInto("taste_picks").values({ user_id: user.id, label_id: labelId }).execute();
  await db
    .insertInto("user_taste")
    .values({ user_id: user.id, dim: "label", dim_id: labelId, score: 1 })
    .execute();
  await db
    .insertInto("impressions")
    .values({ user_id: user.id, product_id: productIds[0] ?? "", surface: "explore" })
    .execute();
  await db
    .insertInto("clicks")
    .values({ user_id: user.id, product_id: productIds[0] ?? "", surface: "detail" })
    .execute();
  await db
    .insertInto("feed_snapshots")
    .values({ user_id: user.id, product_ids: productIds })
    .execute();
  await db
    .insertInto("hidden_products")
    .values({ user_id: user.id, product_id: productIds[0] ?? "", taste: JSON.stringify([]) })
    .execute();
  return { boardId: board.id, tagIds: tags.map((tag) => tag.id) };
}

async function rowsReferencing(userId: string): Promise<Record<string, number>> {
  const { rows: columns } = await sql<{ table: string; column: string }>`
    select src.relname as table, att.attname as column
    from pg_constraint con
    join pg_class src on src.oid = con.conrelid
    join pg_attribute att on att.attrelid = con.conrelid and att.attnum = any (con.conkey)
    where con.contype = 'f'
      and con.confrelid = '"user"'::regclass
      and not src.relispartition
  `.execute(db);
  expect(columns.length).toBeGreaterThan(10);
  const counts: Record<string, number> = {};
  for (const { table, column } of columns) {
    const { rows } = await sql<{ count: string }>`
      select count(*) as count from ${sql.table(table)} where ${sql.ref(column)} = ${userId}
    `.execute(db);
    counts[table] = (counts[table] ?? 0) + Number(rows[0]?.count ?? 0);
  }
  return counts;
}

async function userExists(userId: string): Promise<boolean> {
  const row = await db.selectFrom("user").select("id").where("id", "=", userId).executeTakeFirst();
  return row !== undefined;
}

beforeAll(async () => {
  await db
    .insertInto("sources")
    .values({ id: sourceId, kind: "shopify", name: "Deletion Test", domain: "deletion.example" })
    .execute();
  await db
    .insertInto("products")
    .values(
      productIds.map((id, index) => ({
        id,
        source_id: sourceId,
        external_id: `del-${index}`,
        title: `Product ${index}`,
        store_name: "Deletion Test",
        url: `https://deletion.example/products/${index}`,
        currency: "USD",
      })),
    )
    .execute();
  await db
    .insertInto("labels")
    .values({ id: labelId, slug: `deletion-${labelId}`, name: "Deletion", kind: "style" })
    .execute();
});

beforeEach(async () => {
  mock = await mockProviders();
});

afterEach(() => {
  mock.restore();
});

afterAll(async () => {
  if (emails.length > 0) await db.deleteFrom("user").where("email", "in", emails).execute();
  await db.deleteFrom("tags").where("product_id", "in", productIds).execute();
  await db.deleteFrom("products").where("source_id", "=", sourceId).execute();
  await db.deleteFrom("sources").where("id", "=", sourceId).execute();
  await db.deleteFrom("labels").where("id", "=", labelId).execute();
  await db.destroy();
});

describe("DELETE /v1/me", () => {
  it("revokes Apple's token and leaves nothing of the user", async () => {
    const photos = new FakePhotoStore();
    const { app } = testApp(db, mock, {}, { photos });
    const user = await signIn(app, "apple");
    const friend = await signIn(app, "google");
    const { boardId, tagIds } = await giveEverything(user, friend);
    photos.stored.add(`u/${user.id}/photo.jpg`);
    photos.stored.add(`u/${user.id}/abandoned.png`);
    photos.stored.add(`u/${friend.id}/photo.jpg`);
    const before = await rowsReferencing(user.id);
    expect(Object.entries(before).filter(([, count]) => count === 0)).toEqual([]);

    const res = await deleteMe(app, user.authorization);

    expect(res.status).toBe(204);
    expect(await userExists(user.id)).toBe(false);
    expect(Object.entries(await rowsReferencing(user.id)).filter(([, count]) => count > 0)).toEqual(
      [],
    );
    expect(
      await db.selectFrom("board_items").select("tag_id").where("board_id", "=", boardId).execute(),
    ).toEqual([]);
    expect(await db.selectFrom("tags").select("id").where("id", "in", tagIds).execute()).toEqual(
      [],
    );
    expect([...photos.stored]).toEqual([`u/${friend.id}/photo.jpg`]);
    expect(await userExists(friend.id)).toBe(true);
    expect(
      (await app.request("/v1/me", { headers: { authorization: user.authorization } })).status,
    ).toBe(401);

    expect(mock.revokeRequests.map((body) => body.get("client_id")).sort()).toEqual(
      [appleBundleId, appleServiceId].sort(),
    );
    for (const body of mock.revokeRequests) {
      expect(body.get("token")).toBe(`apple-refresh-${user.id}`);
      expect(body.get("token_type_hint")).toBe("refresh_token");
      expect(decodeJwt(body.get("client_secret") ?? "")).toMatchObject({
        iss: "TEAMID0001",
        sub: body.get("client_id"),
        aud: "https://appleid.apple.com",
      });
    }
  });

  it("deletes a Google user without calling Apple", async () => {
    const { app } = testApp(db, mock, {}, { photos: new FakePhotoStore() });
    const user = await signIn(app, "google");

    const res = await deleteMe(app, user.authorization);

    expect(res.status).toBe(204);
    expect(await userExists(user.id)).toBe(false);
    expect(mock.revokeRequests).toEqual([]);
  });

  it("deletes an Apple user who never stored a refresh token without calling Apple", async () => {
    const { app } = testApp(db, mock);
    const res = await app.request("/api/auth/sign-in/social", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        provider: "apple",
        idToken: { token: await mock.appleIdToken({ email: uniqueEmail() }) },
      }),
    });
    const { user } = (await res.json()) as { user: { id: string } };

    const deleted = await deleteMe(app, `Bearer ${res.headers.get("set-auth-token")}`);

    expect(deleted.status).toBe(204);
    expect(await userExists(user.id)).toBe(false);
    expect(mock.revokeRequests).toEqual([]);
  });

  it("still deletes when Apple says the token was already revoked", async () => {
    const { app } = testApp(db, mock);
    const user = await signIn(app, "apple");
    mock.appleRevokeResponse = { status: 400, body: { error: "invalid_grant" } };
    const log = vi.spyOn(console, "error").mockImplementation(() => {});

    const res = await deleteMe(app, user.authorization);

    expect(res.status).toBe(204);
    expect(await userExists(user.id)).toBe(false);
    const logged = JSON.stringify(log.mock.calls);
    expect(logged).not.toContain("apple-refresh-");
    expect(logged).not.toContain(mock.revokeRequests[0]?.get("client_secret"));
    log.mockRestore();
  });

  it("deletes nothing and answers 503 when Apple fails", async () => {
    const photos = new FakePhotoStore();
    const { app } = testApp(db, mock, {}, { photos });
    const user = await signIn(app, "apple");
    photos.stored.add(`u/${user.id}/photo.jpg`);
    mock.appleRevokeResponse = { status: 503, body: {} };
    const log = vi.spyOn(console, "error").mockImplementation(() => {});

    const res = await deleteMe(app, user.authorization);

    expect(res.status).toBe(503);
    expect(await res.json()).toEqual({ error: "apple_unavailable" });
    expect(await userExists(user.id)).toBe(true);
    expect(photos.stored.has(`u/${user.id}/photo.jpg`)).toBe(true);
    log.mockRestore();
  });

  it("keeps the account and answers 500 when Apple's key is gone", async () => {
    const { app: withKey } = testApp(db, mock);
    const user = await signIn(withKey, "apple");
    const { app } = testApp(db);
    const log = vi.spyOn(console, "error").mockImplementation(() => {});

    const res = await deleteMe(app, user.authorization);

    expect(res.status).toBe(500);
    expect(await res.json()).toEqual({ error: "apple_misconfigured" });
    expect(await userExists(user.id)).toBe(true);
    expect(mock.revokeRequests).toEqual([]);
    expect(log).toHaveBeenCalledWith(expect.stringContaining("isn't configured"), {
      userId: user.id,
    });
    log.mockRestore();
  });

  it.each([
    ["invalid_client", { status: 400, body: { error: "invalid_client" } }],
    ["another 4xx", { status: 401, body: {} }],
  ])("keeps the account and answers 500 when Apple answers %s", async (_, response) => {
    const { app } = testApp(db, mock);
    const user = await signIn(app, "apple");
    mock.appleRevokeResponseFor = { [appleServiceId]: response };
    const log = vi.spyOn(console, "error").mockImplementation(() => {});

    const res = await deleteMe(app, user.authorization);

    expect(res.status).toBe(500);
    expect(await res.json()).toEqual({ error: "apple_misconfigured" });
    expect(await userExists(user.id)).toBe(true);
    expect(log).toHaveBeenCalledWith("apple token revoke refused our credentials", {
      userId: user.id,
    });
    const logged = JSON.stringify(log.mock.calls);
    expect(logged).not.toContain("apple-refresh-");
    log.mockRestore();
  });

  it("deletes when one client id revokes and the other answers invalid_grant", async () => {
    const { app } = testApp(db, mock);
    const user = await signIn(app, "apple");
    mock.appleRevokeResponseFor = {
      [appleServiceId]: { status: 400, body: { error: "invalid_grant" } },
    };

    const res = await deleteMe(app, user.authorization);

    expect(res.status).toBe(204);
    expect(await userExists(user.id)).toBe(false);
    expect(mock.revokeRequests).toHaveLength(2);
  });

  it("deletes without a revoke when the stored token won't decrypt", async () => {
    const { app } = testApp(db, mock);
    const user = await signIn(app, "apple");
    await db
      .updateTable("account")
      .set({ refreshToken: "not-an-encrypted-token" })
      .where("userId", "=", user.id)
      .where("providerId", "=", "apple")
      .execute();
    const log = vi.spyOn(console, "error").mockImplementation(() => {});

    const res = await deleteMe(app, user.authorization);

    expect(res.status).toBe(204);
    expect(await userExists(user.id)).toBe(false);
    expect(mock.revokeRequests).toEqual([]);
    expect(JSON.stringify(log.mock.calls)).not.toContain("not-an-encrypted-token");
    log.mockRestore();
  });

  it("deletes the user row before the photos", async () => {
    const userExistedAtPhotoDelete: boolean[] = [];
    const photos = new (class extends FakePhotoStore {
      override async deletePrefix(prefix: string): Promise<number> {
        userExistedAtPhotoDelete.push(await userExists(prefix.split("/")[1] ?? ""));
        return super.deletePrefix(prefix);
      }
    })();
    const { app } = testApp(db, mock, {}, { photos });
    const user = await signIn(app, "google");

    expect((await deleteMe(app, user.authorization)).status).toBe(204);
    expect(userExistedAtPhotoDelete).toEqual([false]);
  });

  it("still answers 204 and logs the user id when the photos can't be deleted", async () => {
    const photos = new FakePhotoStore();
    photos.deleteError = new Error("bucket down");
    const { app } = testApp(db, mock, {}, { photos });
    const user = await signIn(app, "google");
    const log = vi.spyOn(console, "error").mockImplementation(() => {});

    const res = await deleteMe(app, user.authorization);

    expect(res.status).toBe(204);
    expect(await userExists(user.id)).toBe(false);
    expect(log).toHaveBeenCalledWith("profile photo deletion failed after account deletion", {
      userId: user.id,
      name: "Error",
    });
    log.mockRestore();
  });

  it("keeps the account and answers 503 when the profile has a photo but no bucket is configured", async () => {
    const { app } = testApp(db, mock);
    const user = await signIn(app, "google");
    await db
      .insertInto("profiles")
      .values({
        user_id: user.id,
        username: `del${randomUUID().replace(/-/g, "").slice(0, 12)}`,
        name: "Has Photo",
        photo_key: `u/${user.id}/photo.jpg`,
      })
      .execute();

    const res = await deleteMe(app, user.authorization);

    expect(res.status).toBe(503);
    expect(await res.json()).toEqual({ error: "photo_unavailable" });
    expect(await userExists(user.id)).toBe(true);
  });

  it("deletes without a bucket when the profile has no photo", async () => {
    const { app } = testApp(db, mock);
    const user = await signIn(app, "google");

    expect((await deleteMe(app, user.authorization)).status).toBe(204);
    expect(await userExists(user.id)).toBe(false);
  });

  it("gives up on Apple's revoke after the timeout", async () => {
    mock.appleRevokeHangs = true;
    const key = { teamId: "TEAMID0001", keyId: mock.appleKeyId, privateKey: mock.applePrivateKey };

    expect(await revokeAppleRefreshToken(key, appleBundleId, "apple-refresh", 50)).toBe(
      "unavailable",
    );
  });

  it("answers 401 without a session", async () => {
    const { app } = testApp(db, mock);

    expect((await deleteMe(app)).status).toBe(401);
  });
});
