import { randomUUID } from "node:crypto";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { newInviteCode } from "../src/invites.js";
import { FixedWindowLimiter } from "../src/rate-limit.js";
import { mockProviders, type ProviderMock, testApp } from "./auth.js";
import { testDb } from "./db.js";
import { FakePhotoStore } from "./photo-store.js";

interface Person {
  id: string;
  token: string;
  username: string;
}

describe("invite routes", () => {
  const db = testDb();
  let mock: ProviderMock;
  let app: ReturnType<typeof testApp>["app"];
  const emails: string[] = [];
  let maya: Person;
  let newcomer: Person;
  let halfway: Person;

  async function signUp(handle: string, step: "profile" | "friends" | "done"): Promise<Person> {
    const email = `${handle}.${randomUUID()}@invites.test`;
    emails.push(email);
    const res = await app.request("/api/auth/sign-in/social", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        provider: "google",
        idToken: { token: await mock.googleIdToken({ email, name: handle }) },
      }),
    });
    const { user } = (await res.json()) as { user: { id: string } };
    const username = `in_${randomUUID().replaceAll("-", "").slice(0, 12)}`;
    await db
      .insertInto("profiles")
      .values({
        user_id: user.id,
        username,
        name: `${handle} Test`,
        pronouns: "they/them",
        photo_key: `u/${user.id}/photo`,
        onboarding_step: step,
      })
      .execute();
    return { id: user.id, token: res.headers.get("set-auth-token") ?? "", username };
  }

  const call = (person: Person, method: string, path: string, body?: unknown) =>
    app.request(`/v1${path}`, {
      method,
      headers: {
        authorization: `Bearer ${person.token}`,
        ...(body === undefined ? {} : { "content-type": "application/json" }),
      },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });

  const lookUp = (code: string, address = "203.0.113.1", on = app) =>
    on.request(`/v1/invites/${code}`, { headers: { "x-real-ip": address } });

  async function codeOf(person: Person): Promise<string> {
    const res = await call(person, "POST", "/invites");
    expect(res.status).toBe(200);
    return ((await res.json()) as { code: string }).code;
  }

  beforeAll(async () => {
    mock = await mockProviders();
    app = testApp(db, mock, {}, { photos: new FakePhotoStore() }).app;
    maya = await signUp("maya", "done");
    newcomer = await signUp("newcomer", "friends");
    halfway = await signUp("halfway", "profile");
  });

  beforeEach(async () => {
    app = testApp(db, mock, {}, { photos: new FakePhotoStore() }).app;
    await db.deleteFrom("friend_requests").where("from_id", "=", newcomer.id).execute();
  });

  afterAll(async () => {
    await db.deleteFrom("user").where("email", "in", emails).execute();
    mock.restore();
    await db.destroy();
  });

  it("makes long random codes that differ every time", () => {
    const codes = Array.from({ length: 1000 }, newInviteCode);
    expect(new Set(codes).size).toBe(1000);
    for (const code of codes) expect(code).toMatch(/^[A-Za-z0-9]{22}$/);
  });

  it("gives each person one code and keeps it, also when asked at once", async () => {
    const codes = await Promise.all([codeOf(maya), codeOf(maya), codeOf(maya)]);
    expect(new Set(codes).size).toBe(1);
    expect(await codeOf(maya)).toBe(codes[0]);
    expect(await codeOf(newcomer)).not.toBe(codes[0]);
  });

  it("makes no code signed out or before the profile is made", async () => {
    expect((await app.request("/v1/invites", { method: "POST" })).status).toBe(401);
    const res = await call(halfway, "POST", "/invites");
    expect(res.status).toBe(409);
    expect(await res.json()).toEqual({ error: "profile_required" });
  });

  it("shows anyone with the code the inviter's name and photo and nothing else", async () => {
    const res = await lookUp(await codeOf(maya));
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ name: "maya Test", photoKey: `u/${maya.id}/photo` });
  });

  it("answers the same for codes that never existed and for a deleted account", async () => {
    const leaving = await signUp("leaving", "done");
    const code = await codeOf(leaving);
    expect((await lookUp(code)).status).toBe(200);
    expect((await call(leaving, "DELETE", "/me")).status).toBe(204);

    const answers = await Promise.all(
      [code, newInviteCode(), "x", maya.username, maya.id, "a".repeat(500)].map(async (value) => {
        const res = await lookUp(value);
        return { status: res.status, body: await res.text() };
      }),
    );
    for (const answer of answers) {
      expect(answer).toEqual({ status: 404, body: '{"error":"not_found"}' });
    }
  });

  it("matches codes exactly", async () => {
    const code = await codeOf(maya);
    const swapped = code.replace(/[a-z]/i, (letter) =>
      letter === letter.toLowerCase() ? letter.toUpperCase() : letter.toLowerCase(),
    );
    for (const value of [code.slice(0, -1), `${code}a`, "%25", swapped]) {
      expect((await lookUp(value)).status).toBe(404);
    }
  });

  it("can't be listed", async () => {
    expect((await call(maya, "GET", "/invites")).status).toBe(404);
    expect((await app.request("/v1/invites/")).status).toBe(404);
  });

  it("limits lookups per client address and codes per user", async () => {
    const limited = testApp(
      db,
      mock,
      {},
      {
        inviteLimiter: new FixedWindowLimiter(1, 60_000),
        inviteLookupLimiter: new FixedWindowLimiter(2, 60_000),
      },
    ).app;
    const ask = (person: Person) =>
      limited.request("/v1/invites", {
        method: "POST",
        headers: { authorization: `Bearer ${person.token}` },
      });
    expect((await ask(maya)).status).toBe(200);
    expect((await ask(maya)).status).toBe(429);
    expect((await ask(newcomer)).status).toBe(200);

    expect((await lookUp("guess-1", "203.0.113.7", limited)).status).toBe(404);
    expect((await lookUp("guess-2", "203.0.113.7", limited)).status).toBe(404);
    const blocked = await lookUp("guess-3", "203.0.113.7", limited);
    expect(blocked.status).toBe(429);
    expect(blocked.headers.get("retry-after")).toBeTruthy();
    expect((await lookUp("guess-1", "203.0.113.8", limited)).status).toBe(404);
  });

  it("sends the inviter a friend request by code", async () => {
    const inviteCode = await codeOf(maya);
    const sent = await call(newcomer, "POST", "/friend-requests", { inviteCode });
    expect(sent.status).toBe(201);
    expect(await sent.json()).toMatchObject({
      user: { id: maya.id, username: maya.username, name: "maya Test" },
    });
    const again = await call(newcomer, "POST", "/friend-requests", { inviteCode });
    expect(again.status).toBe(200);

    expect((await call(maya, "POST", "/friend-requests", { inviteCode })).status).toBe(422);
    const unknown = await call(newcomer, "POST", "/friend-requests", {
      inviteCode: newInviteCode(),
    });
    expect(unknown.status).toBe(404);
    const both = await call(newcomer, "POST", "/friend-requests", {
      inviteCode,
      username: maya.username,
    });
    expect(both.status).toBe(400);
  });
});
