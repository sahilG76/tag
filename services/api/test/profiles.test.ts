import { randomUUID } from "node:crypto";
import { sql } from "kysely";
import { afterAll, afterEach, beforeEach, describe, expect, it } from "vitest";
import { FixedWindowLimiter } from "../src/rate-limit.js";
import { PROFILE_PHOTO_JOB_KIND, photoOriginalKey } from "../src/routes/me.js";
import { isValidUsername, normalizeUsername, usernameCandidates } from "../src/usernames.js";
import { mockProviders, type ProviderMock, testApp } from "./auth.js";
import { testDb } from "./db.js";
import { FakePhotoStore } from "./photo-store.js";

const db = testDb();
let mock: ProviderMock;
const emails: string[] = [];

beforeEach(async () => {
  mock = await mockProviders();
});

afterEach(() => {
  mock.restore();
});

afterAll(async () => {
  if (emails.length > 0) await db.deleteFrom("user").where("email", "in", emails).execute();
  await db.destroy();
});

type App = ReturnType<typeof testApp>["app"];

interface Client {
  id: string;
  request: (path: string, init?: { method?: string; body?: unknown }) => Promise<Response>;
}

async function signIn(app: App, name = "Alex Kim"): Promise<Client> {
  const email = `profiles.${randomUUID()}@profiles-test.invalid`;
  emails.push(email);
  const res = await app.request("/api/auth/sign-in/social", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
      provider: "google",
      idToken: { token: await mock.googleIdToken({ sub: `google-${randomUUID()}`, email, name }) },
    }),
  });
  expect(res.status).toBe(200);
  const token = res.headers.get("set-auth-token");
  const { user } = (await res.json()) as { user: { id: string } };
  return {
    id: user.id,
    request: async (path, init = {}) =>
      app.request(path, {
        method: init.method ?? "GET",
        headers: {
          authorization: `Bearer ${token}`,
          ...(init.body !== undefined ? { "content-type": "application/json" } : {}),
        },
        ...(init.body !== undefined ? { body: JSON.stringify(init.body) } : {}),
      }),
  };
}

function uniqueUsername(prefix = "u"): string {
  return `${prefix}${randomUUID().replace(/-/g, "").slice(0, 12)}`;
}

const putUsername = (client: Client, username: string) =>
  client.request("/v1/me/username", { method: "PUT", body: { username } });

const checkUsername = (client: Client, username: string) =>
  client.request(`/v1/usernames/${encodeURIComponent(username)}/available`);

describe("username rules", () => {
  it.each([
    ["abc", true],
    ["a.b_c", true],
    ["user123", true],
    ["a".repeat(20), true],
    ["ab", false],
    ["a".repeat(21), false],
    ["has space", false],
    ["dash-name", false],
    ["emoji😀", false],
    ["ALEX", false],
  ])("%s valid: %s", (username, valid) => {
    expect(isValidUsername(username)).toBe(valid);
  });

  it("normalizes case, spaces and a leading @", () => {
    expect(normalizeUsername("  @Alex.Kim ")).toBe("alex.kim");
  });

  it("builds only valid suggestions, never the request itself", () => {
    const candidates = usernameCandidates("alex", "Alex Kim");
    expect(candidates.length).toBeGreaterThan(0);
    expect(candidates).not.toContain("alex");
    for (const candidate of candidates) expect(isValidUsername(candidate)).toBe(true);
    expect(candidates).toContain("alex.kim");
  });

  it("suggests from the name when the request has nothing usable", () => {
    const candidates = usernameCandidates("!!", "José Núñez");
    expect(candidates).toContain("jose.nunez");
  });

  it("never suggests a reserved username", () => {
    const candidates = usernameCandidates("!!", "Search");
    expect(candidates.length).toBeGreaterThan(0);
    expect(candidates).not.toContain("search");
  });

  it("falls back to a generic root with no usable request or name", () => {
    const candidates = usernameCandidates("", "");
    expect(candidates.length).toBeGreaterThan(0);
    for (const candidate of candidates) expect(isValidUsername(candidate)).toBe(true);
  });
});

describe("GET /v1/me", () => {
  it("before a profile exists, prefills the name and starts onboarding at profile", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app, "Maya Lin");

    const res = await client.request("/v1/me");

    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({
      id: client.id,
      username: null,
      name: "Maya Lin",
      pronouns: null,
      photoKey: null,
      onboardingStep: "profile",
    });
  });

  it("needs a session", async () => {
    const { app } = testApp(db, mock);
    expect((await app.request("/v1/me", { method: "PATCH", body: "{}" })).status).toBe(401);
    expect((await app.request("/v1/me/username", { method: "PUT", body: "{}" })).status).toBe(401);
    expect((await app.request("/v1/me/photo", { method: "POST", body: "{}" })).status).toBe(401);
    expect((await app.request("/v1/usernames/alex/available")).status).toBe(401);
  });
});

describe("PUT /v1/me/username", () => {
  it("makes the profile with the sign-in name", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app, "Sam Park");
    const username = uniqueUsername();

    const res = await putUsername(client, username);

    expect(res.status).toBe(201);
    expect(await res.json()).toMatchObject({ id: client.id, username, name: "Sam Park" });
    const row = await db
      .selectFrom("profiles")
      .select(["username", "username_changed_at"])
      .where("user_id", "=", client.id)
      .executeTakeFirstOrThrow();
    expect(row.username).toBe(username);
    expect(row.username_changed_at).not.toBeNull();
  });

  it("normalizes before saving", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app);
    const username = uniqueUsername();

    const res = await putUsername(client, `  @${username.toUpperCase()} `);

    expect(res.status).toBe(201);
    expect(((await res.json()) as { username: string }).username).toBe(username);
  });

  it.each(["ab", "a".repeat(21), "no spaces", "no-dash", "émile"])(
    "refuses %s with suggestions",
    async (username) => {
      const { app } = testApp(db, mock);
      const client = await signIn(app);

      const res = await putUsername(client, username);

      expect(res.status).toBe(422);
      const body = (await res.json()) as { error: string; suggestions: string[] };
      expect(body.error).toBe("username_invalid");
      for (const suggestion of body.suggestions) expect(isValidUsername(suggestion)).toBe(true);
    },
  );

  it("refuses a username someone else has, in any case, with free suggestions", async () => {
    const { app } = testApp(db, mock);
    const first = await signIn(app);
    const second = await signIn(app);
    const username = uniqueUsername();
    expect((await putUsername(first, username)).status).toBe(201);

    const res = await putUsername(second, username.toUpperCase());

    expect(res.status).toBe(409);
    const body = (await res.json()) as { error: string; suggestions: string[] };
    expect(body.error).toBe("username_taken");
    expect(body.suggestions.length).toBeGreaterThan(0);
    expect(body.suggestions).not.toContain(username);
    for (const suggestion of body.suggestions) {
      expect((await checkUsername(second, suggestion)).status).toBe(200);
      expect(
        ((await (await checkUsername(second, suggestion)).json()) as { available: boolean })
          .available,
      ).toBe(true);
    }
  });

  it.each(["search", " @Search "])(
    "refuses the reserved username %j as taken, on a new profile and on a change",
    async (reserved) => {
      const { app } = testApp(db, mock);
      const client = await signIn(app);

      const first = await putUsername(client, reserved);
      expect(first.status).toBe(409);
      const body = (await first.json()) as { error: string; suggestions: string[] };
      expect(body.error).toBe("username_taken");
      expect(body.suggestions.length).toBeGreaterThan(0);
      expect(body.suggestions).not.toContain("search");
      expect(await (await client.request("/v1/me")).json()).toMatchObject({ username: null });

      const username = uniqueUsername();
      expect((await putUsername(client, username)).status).toBe(201);
      expect((await putUsername(client, reserved)).status).toBe(409);
      expect(await (await client.request("/v1/me")).json()).toMatchObject({ username });
    },
  );

  it("changes any time, and frees the old username", async () => {
    const { app } = testApp(db, mock);
    const first = await signIn(app);
    const second = await signIn(app);
    const original = uniqueUsername();
    const renamed = uniqueUsername();
    await putUsername(first, original);
    const before = await db
      .selectFrom("profiles")
      .select("username_changed_at")
      .where("user_id", "=", first.id)
      .executeTakeFirstOrThrow();

    const res = await putUsername(first, renamed);

    expect(res.status).toBe(200);
    expect(((await res.json()) as { username: string }).username).toBe(renamed);
    const after = await db
      .selectFrom("profiles")
      .select("username_changed_at")
      .where("user_id", "=", first.id)
      .executeTakeFirstOrThrow();
    expect(after.username_changed_at?.getTime()).toBeGreaterThanOrEqual(
      before.username_changed_at?.getTime() ?? 0,
    );
    expect((await putUsername(second, original)).status).toBe(201);
  });

  it("keeps the change time when the username is set to what it already is", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app);
    const username = uniqueUsername();
    await putUsername(client, username);
    const changedAt = async () =>
      (
        await db
          .selectFrom("profiles")
          .select("username_changed_at")
          .where("user_id", "=", client.id)
          .executeTakeFirstOrThrow()
      ).username_changed_at?.getTime();
    const before = await changedAt();

    const res = await putUsername(client, username);

    expect(res.status).toBe(200);
    expect(await changedAt()).toBe(before);
  });

  it("needs a name to make the profile when sign-in gave none", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app, "");
    expect(((await (await client.request("/v1/me")).json()) as { name: string }).name).toBe("");

    const res = await putUsername(client, uniqueUsername());

    expect(res.status).toBe(422);
    expect(await res.json()).toEqual({ error: "name_required" });
    const profile = await db
      .selectFrom("profiles")
      .select("user_id")
      .where("user_id", "=", client.id)
      .executeTakeFirst();
    expect(profile).toBeUndefined();
  });

  it("answers 201 when it makes the profile and 200 when it changes the username", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app);

    const made = await putUsername(client, uniqueUsername());
    const renamed = await putUsername(client, uniqueUsername());
    const unchanged = await putUsername(
      client,
      ((await renamed.json()) as { username: string }).username,
    );

    expect(made.status).toBe(201);
    expect(renamed.status).toBe(200);
    expect(unchanged.status).toBe(200);
  });

  it("makes the profile with the name sent", async () => {
    const { app } = testApp(db, mock);
    const nameless = await signIn(app, "");
    const named = await signIn(app, "Sign-in Name");

    const first = await nameless.request("/v1/me/username", {
      method: "PUT",
      body: { username: uniqueUsername(), name: "  Rio  " },
    });
    const second = await named.request("/v1/me/username", {
      method: "PUT",
      body: { username: uniqueUsername(), name: "Chosen Name" },
    });

    expect(first.status).toBe(201);
    expect(((await first.json()) as { name: string }).name).toBe("Rio");
    expect(((await second.json()) as { name: string }).name).toBe("Chosen Name");
  });

  it("doesn't need a name to rename an existing profile", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app, "");
    await client.request("/v1/me/username", {
      method: "PUT",
      body: { username: uniqueUsername(), name: "Rio" },
    });

    const res = await putUsername(client, uniqueUsername());

    expect(res.status).toBe(200);
    expect(((await res.json()) as { name: string }).name).toBe("Rio");
  });

  it.each(["", "   ", "x".repeat(51)])("refuses the name %j", async (name) => {
    const { app } = testApp(db, mock);
    const client = await signIn(app, "");

    const res = await client.request("/v1/me/username", {
      method: "PUT",
      body: { username: uniqueUsername(), name },
    });

    expect(res.status).toBe(400);
    expect(((await res.json()) as { error: string }).error).toBe("invalid_request");
  });

  it("keeps an edited name when the username changes", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app, "Original Name");
    await putUsername(client, uniqueUsername());
    await client.request("/v1/me", { method: "PATCH", body: { name: "Edited Name" } });

    const res = await putUsername(client, uniqueUsername());

    expect(((await res.json()) as { name: string }).name).toBe("Edited Name");
  });
});

describe("GET /v1/usernames/{username}/available", () => {
  it("reports a free username as available", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app);
    const username = uniqueUsername();

    const res = await checkUsername(client, username);

    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ username, available: true, reason: null, suggestions: [] });
  });

  it("reports someone else's username as taken, case-insensitively, with free suggestions", async () => {
    const { app } = testApp(db, mock);
    const owner = await signIn(app);
    const other = await signIn(app);
    const username = uniqueUsername();
    await putUsername(owner, username);

    const res = await checkUsername(other, username.toUpperCase());

    const body = (await res.json()) as {
      username: string;
      available: boolean;
      reason: string;
      suggestions: string[];
    };
    expect(body.username).toBe(username);
    expect(body.available).toBe(false);
    expect(body.reason).toBe("taken");
    expect(body.suggestions.length).toBeGreaterThan(0);
    expect(body.suggestions.length).toBeLessThanOrEqual(3);
    const taken = await db
      .selectFrom("profiles")
      .select("username")
      .where("username", "in", body.suggestions)
      .execute();
    expect(taken).toEqual([]);
  });

  it("reports a reserved username as taken, with free suggestions", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app);

    const body = (await (await checkUsername(client, "Search")).json()) as {
      suggestions: string[];
    };

    expect(body).toMatchObject({ username: "search", available: false, reason: "taken" });
    expect(body.suggestions.length).toBeGreaterThan(0);
    expect(body.suggestions).not.toContain("search");
  });

  it("reports your own username as available", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app);
    const username = uniqueUsername();
    await putUsername(client, username);

    const body = (await (await checkUsername(client, username)).json()) as { available: boolean };

    expect(body.available).toBe(true);
  });

  it.each(["ab", "a".repeat(21), "dash-name", "dot..ok?"])(
    "reports %s as invalid",
    async (username) => {
      const { app } = testApp(db, mock);
      const client = await signIn(app);

      const res = await checkUsername(client, username);

      expect(res.status).toBe(200);
      expect(await res.json()).toMatchObject({ available: false, reason: "invalid" });
    },
  );

  it("is rate-limited per user", async () => {
    let now = 0;
    const { app } = testApp(
      db,
      mock,
      {},
      { usernameLimiter: new FixedWindowLimiter(2, 60_000, () => now) },
    );
    const limited = await signIn(app);
    const other = await signIn(app);

    expect((await checkUsername(limited, uniqueUsername())).status).toBe(200);
    expect((await checkUsername(limited, uniqueUsername())).status).toBe(200);
    const refused = await checkUsername(limited, uniqueUsername());
    expect(refused.status).toBe(429);
    expect(refused.headers.get("retry-after")).toBe("60");
    expect(await refused.json()).toEqual({ error: "rate_limited", retryAfter: 60 });
    expect((await checkUsername(other, uniqueUsername())).status).toBe(200);

    now = 60_000;
    expect((await checkUsername(limited, uniqueUsername())).status).toBe(200);
  });
});

describe("PATCH /v1/me", () => {
  it("needs a profile first", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app);

    const res = await client.request("/v1/me", { method: "PATCH", body: { name: "New" } });

    expect(res.status).toBe(409);
    expect(await res.json()).toEqual({ error: "profile_required" });
  });

  it("changes only the fields sent", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app, "First Name");
    const username = uniqueUsername();
    await putUsername(client, username);

    const named = await client.request("/v1/me", {
      method: "PATCH",
      body: { name: "  Alex  ", pronouns: "they/them" },
    });
    expect(await named.json()).toMatchObject({ username, name: "Alex", pronouns: "they/them" });

    const stepped = await client.request("/v1/me", {
      method: "PATCH",
      body: { onboardingStep: "taste" },
    });
    expect(await stepped.json()).toMatchObject({
      name: "Alex",
      pronouns: "they/them",
      onboardingStep: "taste",
    });

    const cleared = await client.request("/v1/me", { method: "PATCH", body: { pronouns: null } });
    expect(await cleared.json()).toMatchObject({ name: "Alex", pronouns: null });

    const empty = await client.request("/v1/me", { method: "PATCH", body: {} });
    expect(empty.status).toBe(200);
  });

  it("resumes onboarding where it stopped", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app);
    await putUsername(client, uniqueUsername());
    await client.request("/v1/me", { method: "PATCH", body: { onboardingStep: "friends" } });

    const me = (await (await client.request("/v1/me")).json()) as { onboardingStep: string };

    expect(me.onboardingStep).toBe("friends");
  });

  it.each([
    { name: "" },
    { name: "   " },
    { name: "x".repeat(51) },
    { pronouns: "" },
    { pronouns: "x".repeat(31) },
    { onboardingStep: "nowhere" },
  ])("refuses %o", async (body) => {
    const { app } = testApp(db, mock);
    const client = await signIn(app);
    await putUsername(client, uniqueUsername());

    const res = await client.request("/v1/me", { method: "PATCH", body });

    expect(res.status).toBe(400);
    expect(((await res.json()) as { error: string }).error).toBe("invalid_request");
  });
});

describe("profile photo", () => {
  it("answers 503 when photo storage isn't configured", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app);

    const res = await client.request("/v1/me/photo", {
      method: "POST",
      body: { contentType: "image/jpeg", contentLength: 1000 },
    });

    expect(res.status).toBe(503);
    expect(await res.json()).toEqual({ error: "photo_unavailable" });
  });

  it("signs an upload under an unguessable key of the user's own", async () => {
    const photos = new FakePhotoStore();
    const { app } = testApp(db, mock, {}, { photos });
    const client = await signIn(app);

    const res = await client.request("/v1/me/photo", {
      method: "POST",
      body: { contentType: "image/jpeg", contentLength: 123_456 },
    });

    expect(res.status).toBe(201);
    const body = (await res.json()) as {
      key: string;
      uploadUrl: string;
      method: string;
      headers: Record<string, string>;
      expiresAt: string;
    };
    expect(body.key).toMatch(new RegExp(`^u/${client.id}/[0-9a-f]{32}$`));
    expect(body.method).toBe("PUT");
    expect(body.uploadUrl).toContain(`${body.key}/original`);
    expect(body.headers).toMatchObject({
      "Content-Type": "image/jpeg",
      "Content-Length": "123456",
    });
    expect(new Date(body.expiresAt).getTime()).toBeGreaterThan(Date.now());
    expect(photos.presigned).toEqual([
      { key: `${body.key}/original`, contentType: "image/jpeg", contentLength: 123_456 },
    ]);

    const again = (await (
      await client.request("/v1/me/photo", {
        method: "POST",
        body: { contentType: "image/png", contentLength: 10 },
      })
    ).json()) as { key: string };
    expect(again.key).not.toBe(body.key);
  });

  it.each([
    { contentType: "image/gif", contentLength: 100 },
    { contentType: "image/jpeg", contentLength: 0 },
    { contentType: "image/jpeg", contentLength: 5 * 1024 * 1024 + 1 },
    { contentType: "image/jpeg", contentLength: 1.5 },
  ])("refuses %o", async (body) => {
    const photos = new FakePhotoStore();
    const { app } = testApp(db, mock, {}, { photos });
    const client = await signIn(app);

    const res = await client.request("/v1/me/photo", { method: "POST", body });

    expect(res.status).toBe(400);
    expect(photos.presigned).toEqual([]);
  });

  it("sets the photo once uploaded, queues it for resizing, and removes it", async () => {
    const photos = new FakePhotoStore();
    const { app } = testApp(db, mock, {}, { photos });
    const client = await signIn(app);
    await putUsername(client, uniqueUsername());
    const { key } = (await (
      await client.request("/v1/me/photo", {
        method: "POST",
        body: { contentType: "image/jpeg", contentLength: 1000 },
      })
    ).json()) as { key: string };

    const early = await client.request("/v1/me", { method: "PATCH", body: { photoKey: key } });
    expect(early.status).toBe(422);
    expect(await early.json()).toEqual({ error: "photo_not_found" });

    photos.stored.add(photoOriginalKey(key));
    const set = await client.request("/v1/me", { method: "PATCH", body: { photoKey: key } });
    expect(set.status).toBe(200);
    expect(((await set.json()) as { photoKey: string }).photoKey).toBe(key);
    const jobs = await db
      .selectFrom("jobs")
      .select(["payload", "status"])
      .where("kind", "=", PROFILE_PHOTO_JOB_KIND)
      .where(sql<boolean>`payload->>'key' = ${key}`)
      .execute();
    expect(jobs).toEqual([{ payload: { key }, status: "queued" }]);
    await db
      .deleteFrom("jobs")
      .where("kind", "=", PROFILE_PHOTO_JOB_KIND)
      .where(sql<boolean>`payload->>'key' = ${key}`)
      .execute();

    const removed = await client.request("/v1/me", { method: "PATCH", body: { photoKey: null } });
    expect(((await removed.json()) as { photoKey: null }).photoKey).toBeNull();
  });

  it.each([
    (id: string) => `u/${id}/${"a".repeat(32)}.jpg`,
    (id: string) => `u/${id}/${"a".repeat(32)}/original`,
    (id: string) => `u/${id}/${"a".repeat(31)}`,
  ])("refuses a key that isn't a photo key: %#", async (makeKey) => {
    const photos = new FakePhotoStore();
    const { app } = testApp(db, mock, {}, { photos });
    const client = await signIn(app);
    await putUsername(client, uniqueUsername());
    const key = makeKey(client.id);
    photos.stored.add(key);
    photos.stored.add(photoOriginalKey(key));

    const res = await client.request("/v1/me", { method: "PATCH", body: { photoKey: key } });

    expect(res.status).toBe(422);
    expect(await res.json()).toEqual({ error: "photo_not_found" });
  });

  it("answers a null photoKey while the stored key is in an older format", async () => {
    const { app } = testApp(db, mock);
    const client = await signIn(app);
    await putUsername(client, uniqueUsername());
    await db
      .updateTable("profiles")
      .set({ photo_key: `u/${client.id}/${"a".repeat(32)}.jpg` })
      .where("user_id", "=", client.id)
      .execute();

    const res = await client.request("/v1/me");

    expect(res.status).toBe(200);
    expect(((await res.json()) as { photoKey: string | null }).photoKey).toBeNull();
  });

  it("refuses another user's photo key", async () => {
    const photos = new FakePhotoStore();
    const { app } = testApp(db, mock, {}, { photos });
    const owner = await signIn(app);
    const other = await signIn(app);
    await putUsername(other, uniqueUsername());
    const { key } = (await (
      await owner.request("/v1/me/photo", {
        method: "POST",
        body: { contentType: "image/jpeg", contentLength: 1000 },
      })
    ).json()) as { key: string };
    photos.stored.add(photoOriginalKey(key));

    const res = await other.request("/v1/me", { method: "PATCH", body: { photoKey: key } });

    expect(res.status).toBe(422);
    expect(await res.json()).toEqual({ error: "photo_not_found" });
  });
});

describe("FixedWindowLimiter", () => {
  it("allows the limit per window, then resets", () => {
    let now = 1_000;
    const limiter = new FixedWindowLimiter(2, 10_000, () => now);

    expect(limiter.take("a")).toEqual({ ok: true });
    expect(limiter.take("a")).toEqual({ ok: true });
    expect(limiter.take("a")).toEqual({ ok: false, retryAfterSeconds: 10 });
    expect(limiter.take("b")).toEqual({ ok: true });
    now += 9_500;
    expect(limiter.take("a")).toEqual({ ok: false, retryAfterSeconds: 1 });
    now += 500;
    expect(limiter.take("a")).toEqual({ ok: true });
  });
});
