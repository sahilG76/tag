import { randomUUID } from "node:crypto";
import { type KyselyPlugin, sql } from "kysely";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { FixedWindowLimiter } from "../src/rate-limit.js";
import { mockProviders, type ProviderMock, testApp } from "./auth.js";
import { testDb } from "./db.js";

interface Person {
  id: string;
  token: string;
  username: string;
}

interface UserProfile {
  id: string;
  username: string;
  name: string;
  photoKey: string | null;
  connection: "self" | "none" | "requested" | "incoming" | "friend";
  requestId: string | null;
  pronouns: string | null;
  boards: { id: string; name: string; visibility: string; tagCount: number; cover: unknown[] }[];
}

const sourceId = randomUUID();
const productId = randomUUID();

describe("GET /v1/users/{username}", () => {
  const db = testDb();
  let mock: ProviderMock;
  let app: ReturnType<typeof testApp>["app"];
  const emails: string[] = [];
  let alex: Person;
  let maya: Person;
  let halfway: Person;
  let summer: string;
  let home: string;
  let secret: string;

  async function signUp(handle: string, step: "profile" | "done"): Promise<Person> {
    const email = `${randomUUID()}@profile.test`;
    emails.push(email);
    const res = await app.request("/api/auth/sign-in/social", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        provider: "google",
        idToken: { token: await mock.googleIdToken({ email }) },
      }),
    });
    const { id } = await db
      .selectFrom("user")
      .select("id")
      .where("email", "=", email)
      .executeTakeFirstOrThrow();
    const username = `${handle}_${id.replace(/-/g, "").slice(-10)}`;
    await db
      .insertInto("profiles")
      .values({
        user_id: id,
        username,
        name: `${handle} test`,
        pronouns: "she/her",
        photo_key: `u/${id}/photo`,
        onboarding_step: step,
      })
      .execute();
    return { id, token: res.headers.get("set-auth-token") ?? "", username };
  }

  const call = (person: Person, method: string, path: string, body?: unknown) =>
    app.request(`/v1${path}`, {
      method,
      headers: { authorization: `Bearer ${person.token}`, "content-type": "application/json" },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });

  async function open(viewer: Person, username: string): Promise<UserProfile> {
    const res = await call(viewer, "GET", `/users/${encodeURIComponent(username)}`);
    expect(res.status).toBe(200);
    return (await res.json()) as UserProfile;
  }

  async function board(owner: Person, name: string, visibility: "private" | "friends") {
    const res = await call(owner, "POST", "/boards", { name });
    const { id } = (await res.json()) as { id: string };
    await call(owner, "PATCH", `/boards/${id}`, { visibility });
    return id;
  }

  async function request(from: Person, to: Person): Promise<string> {
    const res = await call(from, "POST", "/friend-requests", { userId: to.id });
    expect(res.status).toBe(201);
    return ((await res.json()) as { id: string }).id;
  }

  async function befriend(from: Person, to: Person) {
    const id = await request(from, to);
    expect((await call(to, "POST", `/friend-requests/${id}/accept`)).status).toBe(200);
  }

  const asStranger = (person: Person, name: string) => ({
    id: person.id,
    username: person.username,
    name,
    photoKey: `u/${person.id}/photo`,
    connection: "none",
    requestId: null,
    pronouns: null,
    boards: [],
  });

  beforeAll(async () => {
    mock = await mockProviders();
    const limiter = () => new FixedWindowLimiter(1000, 60_000);
    ({ app } = testApp(
      db,
      mock,
      {},
      { userProfileLimiter: limiter(), friendRequestLimiter: limiter() },
    ));
    await db
      .insertInto("sources")
      .values({ id: sourceId, kind: "shopify", name: "Profile", domain: `${sourceId}.example` })
      .execute();
    await db
      .insertInto("products")
      .values({
        id: productId,
        source_id: sourceId,
        external_id: "profile-1",
        title: "Coat",
        store_name: "Profile Test",
        url: "https://profile.example/1",
        currency: "USD",
        image_key: "products/1/1080.webp",
        image_w: 1080,
        image_h: 1350,
      })
      .execute();
    alex = await signUp("alex", "done");
    maya = await signUp("maya", "done");
    halfway = await signUp("half", "profile");
    summer = await board(maya, "Summer", "friends");
    home = await board(maya, "Home", "friends");
    secret = await board(maya, "Secret", "private");
    const tagged = await call(maya, "POST", "/tags", {
      productId,
      boardIds: [summer, secret],
      source: "explore",
    });
    expect(tagged.status).toBe(201);
    await db
      .updateTable("boards")
      .set({ updated_at: sql`now() - interval '1 day'` })
      .where("id", "=", home)
      .execute();
  });

  beforeEach(async () => {
    const ids = [alex.id, maya.id];
    await db.deleteFrom("friend_requests").where("from_id", "in", ids).execute();
    await db.deleteFrom("friendships").where("user_a", "in", ids).execute();
  });

  afterAll(async () => {
    await db.deleteFrom("user").where("email", "in", emails).execute();
    await db.deleteFrom("products").where("source_id", "=", sourceId).execute();
    await db.deleteFrom("sources").where("id", "=", sourceId).execute();
    mock.restore();
    await db.destroy();
  });

  it("needs a session", async () => {
    expect((await app.request(`/v1/users/${maya.username}`)).status).toBe(401);
  });

  it("shows a friend pronouns and friends-visible boards, most recently changed first", async () => {
    await befriend(alex, maya);

    const profile = await open(alex, maya.username);
    expect(profile).toMatchObject({
      id: maya.id,
      name: "maya test",
      photoKey: `u/${maya.id}/photo`,
      connection: "friend",
      requestId: null,
      pronouns: "she/her",
    });
    expect(profile.boards.map((b) => [b.id, b.name, b.visibility, b.tagCount])).toEqual([
      [summer, "Summer", "friends", 1],
      [home, "Home", "friends", 0],
    ]);
    expect(profile.boards[0]?.cover).toEqual([
      { key: "products/1/1080.webp", width: 1080, height: 1350, blurhash: null },
    ]);
  });

  it("shows a non-friend only name, username and photo", async () => {
    expect(await open(alex, maya.username)).toEqual(asStranger(maya, "maya test"));
  });

  it("shows both sides of a pending request where it stands, and nothing more", async () => {
    const requestId = await request(alex, maya);
    expect(await open(alex, maya.username)).toEqual({
      ...asStranger(maya, "maya test"),
      connection: "requested",
      requestId,
    });
    expect(await open(maya, alex.username)).toEqual({
      ...asStranger(alex, "alex test"),
      connection: "incoming",
      requestId,
    });
  });

  it("still says requested after a silent decline", async () => {
    const requestId = await request(alex, maya);
    await call(maya, "POST", `/friend-requests/${requestId}/decline`);
    expect(await open(alex, maya.username)).toMatchObject({ connection: "requested", requestId });
    expect(await open(maya, alex.username)).toMatchObject({ connection: "none", requestId: null });
  });

  it("closes to both people on the next read after an unfriend", async () => {
    await befriend(alex, maya);
    expect((await open(alex, maya.username)).boards).toHaveLength(2);

    await call(maya, "DELETE", `/friends/${alex.id}`);
    expect(await open(alex, maya.username)).toEqual(asStranger(maya, "maya test"));
    expect(await open(maya, alex.username)).toEqual(asStranger(alex, "alex test"));
  });

  it("drops a board switched back to private on the next read", async () => {
    await befriend(alex, maya);
    await call(maya, "PATCH", `/boards/${summer}`, { visibility: "private" });
    const names = (await open(alex, maya.username)).boards.map((b) => b.name);
    await call(maya, "PATCH", `/boards/${summer}`, { visibility: "friends" });
    expect(names).toEqual(["Home"]);
  });

  it("shows your own profile as a friend would see it", async () => {
    const own = await open(maya, maya.username);
    expect(own).toMatchObject({ connection: "self", requestId: null, pronouns: "she/her" });
    expect(own.boards.map((b) => b.name)).toEqual(["Summer", "Home"]);
  });

  describe("when the friendship changes while the profile is being read", () => {
    async function openWith(change: () => Promise<unknown>) {
      let pending = true;
      const plugin: KyselyPlugin = {
        transformQuery: ({ node }) => node,
        transformResult: async ({ result }) => {
          if (pending && result.rows.some((row) => "friend" in row)) {
            pending = false;
            await change();
          }
          return result;
        },
      };
      const { app: racing } = testApp(db.withPlugin(plugin), mock);
      const res = await racing.request(`/v1/users/${maya.username}`, {
        headers: { authorization: `Bearer ${alex.token}` },
      });
      expect(res.status).toBe(200);
      expect(pending).toBe(false);
      return (await res.json()) as UserProfile;
    }

    it("shows the friend view to someone who just became a friend", async () => {
      const profile = await openWith(() => befriend(alex, maya));
      expect(profile).toMatchObject({
        connection: "friend",
        requestId: null,
        pronouns: "she/her",
      });
      expect(profile.boards.map((b) => b.name)).toEqual(["Summer", "Home"]);
    });

    it("hides pronouns and boards from someone just unfriended", async () => {
      await befriend(alex, maya);
      const profile = await openWith(async () => call(maya, "DELETE", `/friends/${alex.id}`));
      expect(profile).toEqual(asStranger(maya, "maya test"));
    });
  });

  it("opens your own profile before it is finished", async () => {
    expect(await open(halfway, halfway.username)).toMatchObject({ connection: "self" });
  });

  it("ignores case and a leading @", async () => {
    expect((await open(alex, `@${maya.username.toUpperCase()}`)).id).toBe(maya.id);
  });

  it("answers 404 for unknown and impossible usernames and unfinished profiles", async () => {
    for (const username of ["nobody.here.xyz", "no", "a b c", halfway.username]) {
      const res = await call(alex, "GET", `/users/${encodeURIComponent(username)}`);
      expect(res.status).toBe(404);
      expect(await res.json()).toEqual({ error: "not_found" });
    }
  });

  it("leaves /users/search to user search", async () => {
    const res = await call(alex, "GET", `/users/search?q=${maya.username}`);
    expect(await res.json()).toMatchObject({ users: [{ id: maya.id }] });
  });

  it("is rate-limited per user", async () => {
    const { app: limited } = testApp(
      db,
      mock,
      {},
      { userProfileLimiter: new FixedWindowLimiter(1, 60_000) },
    );
    const get = () =>
      limited.request(`/v1/users/${maya.username}`, {
        headers: { authorization: `Bearer ${alex.token}` },
      });
    expect((await get()).status).toBe(200);
    const second = await get();
    expect(second.status).toBe(429);
    expect(second.headers.get("retry-after")).not.toBeNull();
  });
});
