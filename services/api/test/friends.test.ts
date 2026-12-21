import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { visibleBoards } from "../src/authz.js";
import { FixedWindowLimiter } from "../src/rate-limit.js";
import { mockProviders, type ProviderMock, testApp } from "./auth.js";
import { testDb } from "./db.js";

interface Person {
  id: string;
  token: string;
  username: string;
}

interface UserCard {
  id: string;
  username: string;
  name: string;
  photoKey: string | null;
}

interface FriendRequest {
  id: string;
  user: UserCard;
  createdAt: string;
}

interface SearchResult extends UserCard {
  connection: "none" | "requested" | "incoming" | "friend";
  requestId: string | null;
}

describe("friend routes", () => {
  const db = testDb();
  let mock: ProviderMock;
  let app: ReturnType<typeof testApp>["app"];
  const emails: string[] = [];
  let alex: Person;
  let maya: Person;
  let sam: Person;
  let halfway: Person;
  let noProfile: Person;
  let userIds: string[];

  async function signUp(
    handle: string,
    profile: { step: "profile" | "phone" | "done" | null } | null,
  ): Promise<Person> {
    const email = `${handle}@friends.test`;
    emails.push(email);
    const res = await app.request("/api/auth/sign-in/social", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        provider: "google",
        idToken: { token: await mock.googleIdToken({ email, name: handle }) },
      }),
    });
    const token = res.headers.get("set-auth-token") ?? "";
    const user = await db
      .selectFrom("user")
      .select("id")
      .where("email", "=", email)
      .executeTakeFirstOrThrow();
    const username = `fr_${handle}`;
    if (profile) {
      await db
        .insertInto("profiles")
        .values({
          user_id: user.id,
          username,
          name: `${handle[0]?.toUpperCase()}${handle.slice(1)} Test`,
          pronouns: "they/them",
          onboarding_step: profile.step,
        })
        .execute();
    }
    return { id: user.id, token, username };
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

  const send = (from: Person, to: Person) =>
    call(from, "POST", "/friend-requests", { userId: to.id });

  async function sendOk(from: Person, to: Person) {
    const res = await send(from, to);
    expect(res.status).toBe(201);
    return ((await res.json()) as FriendRequest).id;
  }

  async function requests(person: Person) {
    const res = await call(person, "GET", "/friend-requests");
    expect(res.status).toBe(200);
    return (await res.json()) as { incoming: FriendRequest[]; outgoing: FriendRequest[] };
  }

  async function friendsOf(person: Person) {
    const res = await call(person, "GET", "/friends");
    expect(res.status).toBe(200);
    return ((await res.json()) as { friends: (UserCard & { pronouns: string | null })[] }).friends;
  }

  async function search(person: Person, q: string) {
    const res = await call(person, "GET", `/users/search?q=${encodeURIComponent(q)}`);
    expect(res.status).toBe(200);
    return ((await res.json()) as { users: SearchResult[] }).users;
  }

  async function connection(viewer: Person, other: Person) {
    const found = (await search(viewer, other.username)).find((user) => user.id === other.id);
    return found ? { connection: found.connection, requestId: found.requestId } : undefined;
  }

  beforeAll(async () => {
    mock = await mockProviders();
    ({ app } = testApp(
      db,
      mock,
      {},
      {
        userSearchLimiter: new FixedWindowLimiter(1000, 60_000),
        friendRequestLimiter: new FixedWindowLimiter(1000, 60_000),
      },
    ));
    alex = await signUp("alex", { step: "done" });
    maya = await signUp("maya", { step: "done" });
    sam = await signUp("sam", { step: "phone" });
    halfway = await signUp("halfway", { step: null });
    noProfile = await signUp("noprofile", null);
    userIds = [alex, maya, sam, halfway, noProfile].map((person) => person.id);
  });

  beforeEach(async () => {
    await db
      .deleteFrom("friend_requests")
      .where((eb) => eb.or([eb("from_id", "in", userIds), eb("to_id", "in", userIds)]))
      .execute();
    await db
      .deleteFrom("friendships")
      .where((eb) => eb.or([eb("user_a", "in", userIds), eb("user_b", "in", userIds)]))
      .execute();
  });

  afterAll(async () => {
    await db.deleteFrom("user").where("email", "in", emails).execute();
    mock.restore();
    await db.destroy();
  });

  describe("the friend request table (Product Spec §3)", () => {
    it("not connected: the sender sees Add and the recipient sees nothing", async () => {
      expect(await connection(alex, maya)).toEqual({ connection: "none", requestId: null });
      expect(await requests(maya)).toEqual({ incoming: [], outgoing: [] });
    });

    it("pending: the sender sees Requested and the recipient sees the request", async () => {
      const id = await sendOk(alex, maya);

      expect(await connection(alex, maya)).toEqual({ connection: "requested", requestId: id });
      expect(await connection(maya, alex)).toEqual({ connection: "incoming", requestId: id });
      const forAlex = await requests(alex);
      expect(forAlex.incoming).toEqual([]);
      expect(forAlex.outgoing.map((r) => [r.id, r.user.id])).toEqual([[id, maya.id]]);
      const forMaya = await requests(maya);
      expect(forMaya.outgoing).toEqual([]);
      expect(forMaya.incoming).toEqual([
        {
          id,
          user: { id: alex.id, username: alex.username, name: "Alex Test", photoKey: null },
          createdAt: expect.any(String),
        },
      ]);
    });

    it("pending: the sender can cancel, and both are back to not connected", async () => {
      const id = await sendOk(alex, maya);

      expect((await call(alex, "DELETE", `/friend-requests/${id}`)).status).toBe(204);

      expect(await connection(alex, maya)).toEqual({ connection: "none", requestId: null });
      expect(await requests(maya)).toEqual({ incoming: [], outgoing: [] });
      expect(await requests(alex)).toEqual({ incoming: [], outgoing: [] });
    });

    it("accepted: both are friends and the request is gone for both", async () => {
      const id = await sendOk(alex, maya);

      const res = await call(maya, "POST", `/friend-requests/${id}/accept`);
      expect(res.status).toBe(200);
      expect(await res.json()).toEqual({
        friend: {
          id: alex.id,
          username: alex.username,
          name: "Alex Test",
          photoKey: null,
          pronouns: "they/them",
        },
      });

      expect((await friendsOf(alex)).map((f) => f.id)).toEqual([maya.id]);
      expect((await friendsOf(maya)).map((f) => f.id)).toEqual([alex.id]);
      expect(await connection(alex, maya)).toEqual({ connection: "friend", requestId: null });
      expect(await connection(maya, alex)).toEqual({ connection: "friend", requestId: null });
      expect(await requests(alex)).toEqual({ incoming: [], outgoing: [] });
      expect(await requests(maya)).toEqual({ incoming: [], outgoing: [] });
    });

    it("declined: the sender still sees Requested and the recipient sees nothing", async () => {
      const id = await sendOk(alex, maya);

      expect((await call(maya, "POST", `/friend-requests/${id}/decline`)).status).toBe(204);

      expect(await connection(alex, maya)).toEqual({ connection: "requested", requestId: id });
      expect((await requests(alex)).outgoing.map((r) => r.id)).toEqual([id]);
      expect(await connection(maya, alex)).toEqual({ connection: "none", requestId: null });
      expect(await requests(maya)).toEqual({ incoming: [], outgoing: [] });
      expect(await friendsOf(alex)).toEqual([]);
    });

    it("declined: asking again returns the same request silently, without a new one", async () => {
      const id = await sendOk(alex, maya);
      await call(maya, "POST", `/friend-requests/${id}/decline`);

      const again = await send(alex, maya);

      expect(again.status).toBe(200);
      expect(((await again.json()) as FriendRequest).id).toBe(id);
      expect(await requests(maya)).toEqual({ incoming: [], outgoing: [] });
    });

    it("declined: the sender can cancel and later ask again", async () => {
      const declined = await sendOk(alex, maya);
      await call(maya, "POST", `/friend-requests/${declined}/decline`);

      expect((await call(alex, "DELETE", `/friend-requests/${declined}`)).status).toBe(204);
      expect(await connection(alex, maya)).toEqual({ connection: "none", requestId: null });

      const fresh = await sendOk(alex, maya);
      expect(fresh).not.toBe(declined);
      expect((await requests(maya)).incoming.map((r) => r.id)).toEqual([fresh]);
    });

    it("declined: the recipient can still ask the sender later", async () => {
      const declined = await sendOk(alex, maya);
      await call(maya, "POST", `/friend-requests/${declined}/decline`);

      const theirs = await sendOk(maya, alex);

      expect(await connection(alex, maya)).toEqual({ connection: "incoming", requestId: theirs });
      expect((await requests(alex)).outgoing).toEqual([]);
      expect((await call(alex, "POST", `/friend-requests/${theirs}/accept`)).status).toBe(200);
      expect((await friendsOf(maya)).map((f) => f.id)).toEqual([alex.id]);
    });

    it("unfriended: silent, both are back to not connected, and boards close at once", async () => {
      const id = await sendOk(alex, maya);
      await call(maya, "POST", `/friend-requests/${id}/accept`);
      const board = await db
        .insertInto("boards")
        .values({
          owner_id: maya.id,
          name: "Weekend market",
          visibility: "friends",
          position: "a0",
        })
        .returning("id")
        .executeTakeFirstOrThrow();
      const visibleToAlex = () =>
        visibleBoards(db, alex.id).select("id").where("boards.id", "=", board.id).execute();
      expect(await visibleToAlex()).toHaveLength(1);

      expect((await call(alex, "DELETE", `/friends/${maya.id}`)).status).toBe(204);

      expect(await visibleToAlex()).toEqual([]);
      expect(await friendsOf(alex)).toEqual([]);
      expect(await friendsOf(maya)).toEqual([]);
      expect(await connection(alex, maya)).toEqual({ connection: "none", requestId: null });
      expect(await connection(maya, alex)).toEqual({ connection: "none", requestId: null });
      expect(await requests(alex)).toEqual({ incoming: [], outgoing: [] });
      expect(await requests(maya)).toEqual({ incoming: [], outgoing: [] });
      await db.deleteFrom("boards").where("id", "=", board.id).execute();
    });

    it("unfriended: either one can send a new request", async () => {
      const id = await sendOk(alex, maya);
      await call(maya, "POST", `/friend-requests/${id}/accept`);
      await call(maya, "DELETE", `/friends/${alex.id}`);

      const again = await sendOk(maya, alex);

      expect(await connection(alex, maya)).toEqual({ connection: "incoming", requestId: again });
    });
  });

  describe("POST /v1/friend-requests", () => {
    it("sends by username, ignoring case and a leading @", async () => {
      const res = await call(alex, "POST", "/friend-requests", {
        username: `@${maya.username.toUpperCase()}`,
      });

      expect(res.status).toBe(201);
      expect(((await res.json()) as FriendRequest).user.id).toBe(maya.id);
    });

    it("keeps one open request per pair", async () => {
      const id = await sendOk(alex, maya);

      const again = await send(alex, maya);
      expect(again.status).toBe(200);
      expect(((await again.json()) as FriendRequest).id).toBe(id);

      const reverse = await send(maya, alex);
      expect(reverse.status).toBe(409);
      expect(await reverse.json()).toEqual({ error: "request_received", requestId: id });
    });

    it("answers already_friends between friends", async () => {
      const id = await sendOk(alex, maya);
      await call(maya, "POST", `/friend-requests/${id}/accept`);

      const res = await send(maya, alex);

      expect(res.status).toBe(409);
      expect(await res.json()).toEqual({ error: "already_friends" });
    });

    it("refuses a request to yourself", async () => {
      const res = await send(alex, alex);

      expect(res.status).toBe(422);
      expect(await res.json()).toEqual({ error: "cannot_add_self" });
    });

    it("needs the sender to have finished Make your profile", async () => {
      for (const sender of [noProfile, halfway]) {
        const res = await send(sender, maya);

        expect(res.status).toBe(409);
        expect(await res.json()).toEqual({ error: "profile_required" });
      }
      expect(await requests(maya)).toEqual({ incoming: [], outgoing: [] });
    });

    it("can't reach unknown users or profiles still on Make your profile", async () => {
      for (const body of [
        { username: "fr_nobody" },
        { userId: halfway.id },
        { username: halfway.username },
        { userId: noProfile.id },
      ]) {
        const res = await call(alex, "POST", "/friend-requests", body);
        expect(res.status).toBe(404);
        expect(await res.json()).toEqual({ error: "user_not_found" });
      }
    });

    it("reaches people still onboarding past Make your profile", async () => {
      expect((await send(alex, sam)).status).toBe(201);
    });

    it("needs exactly one of username and userId", async () => {
      for (const body of [{}, { username: maya.username, userId: maya.id }]) {
        const res = await call(alex, "POST", "/friend-requests", body);
        expect(res.status).toBe(400);
      }
    });

    it("is rate-limited per user", async () => {
      const { app: limited } = testApp(
        db,
        mock,
        {},
        {
          friendRequestLimiter: new FixedWindowLimiter(1, 3_600_000),
        },
      );
      const post = () =>
        limited.request("/v1/friend-requests", {
          method: "POST",
          headers: { authorization: `Bearer ${alex.token}`, "content-type": "application/json" },
          body: JSON.stringify({ userId: maya.id }),
        });

      expect((await post()).status).toBe(201);
      const res = await post();
      expect(res.status).toBe(429);
      expect(res.headers.get("retry-after")).toBe("3600");
    });

    it("needs a session", async () => {
      const res = await app.request("/v1/friend-requests", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ userId: maya.id }),
      });
      expect(res.status).toBe(401);
    });
  });

  describe("accept, decline and cancel", () => {
    it("only the recipient can accept or decline, only while pending", async () => {
      const id = await sendOk(alex, maya);

      for (const action of ["accept", "decline"]) {
        const res = await call(alex, "POST", `/friend-requests/${id}/${action}`);
        expect(res.status).toBe(404);
        expect(await res.json()).toEqual({ error: "request_not_found" });
        expect((await call(sam, "POST", `/friend-requests/${id}/${action}`)).status).toBe(404);
      }

      await call(maya, "POST", `/friend-requests/${id}/decline`);
      expect((await call(maya, "POST", `/friend-requests/${id}/accept`)).status).toBe(404);
      expect((await call(maya, "POST", `/friend-requests/${id}/decline`)).status).toBe(404);
    });

    it("only the sender can cancel, and not once accepted", async () => {
      const id = await sendOk(alex, maya);

      expect((await call(maya, "DELETE", `/friend-requests/${id}`)).status).toBe(404);
      await call(maya, "POST", `/friend-requests/${id}/accept`);
      expect((await call(alex, "DELETE", `/friend-requests/${id}`)).status).toBe(404);
      expect((await friendsOf(alex)).map((f) => f.id)).toEqual([maya.id]);
    });

    it("a cancelled request can't be accepted", async () => {
      const id = await sendOk(alex, maya);
      await call(alex, "DELETE", `/friend-requests/${id}`);

      expect((await call(maya, "POST", `/friend-requests/${id}/accept`)).status).toBe(404);
      expect(await friendsOf(maya)).toEqual([]);
    });
  });

  describe("GET /v1/friend-requests", () => {
    it("leaves out people back on Make your profile, both ways", async () => {
      const toAlex = await sendOk(sam, alex);
      const fromAlex = await sendOk(alex, maya);
      expect((await requests(alex)).incoming.map((r) => r.id)).toEqual([toAlex]);
      expect((await requests(alex)).outgoing.map((r) => r.id)).toEqual([fromAlex]);

      const setStep = (person: Person, step: "profile" | "phone" | "done") =>
        db
          .updateTable("profiles")
          .set({ onboarding_step: step })
          .where("user_id", "=", person.id)
          .execute();
      await setStep(sam, "profile");
      await setStep(maya, "profile");
      try {
        expect(await requests(alex)).toEqual({ incoming: [], outgoing: [] });
      } finally {
        await setStep(sam, "phone");
        await setStep(maya, "done");
      }
    });
  });

  describe("GET /v1/friends and DELETE /v1/friends/{userId}", () => {
    it("lists friends by name with pronouns", async () => {
      await call(sam, "POST", `/friend-requests/${await sendOk(alex, sam)}/accept`);
      await call(maya, "POST", `/friend-requests/${await sendOk(alex, maya)}/accept`);

      expect(await friendsOf(alex)).toEqual([
        {
          id: maya.id,
          username: maya.username,
          name: "Maya Test",
          photoKey: null,
          pronouns: "they/them",
        },
        {
          id: sam.id,
          username: sam.username,
          name: "Sam Test",
          photoKey: null,
          pronouns: "they/them",
        },
      ]);
    });

    it("unfriending someone who isn't a friend succeeds and changes nothing", async () => {
      expect((await call(alex, "DELETE", `/friends/${maya.id}`)).status).toBe(204);
    });
  });

  describe("GET /v1/users/search", () => {
    it("matches username prefixes, exact match first, never yourself", async () => {
      const users = await search(alex, "@FR_");
      const ours = users.filter((user) => userIds.includes(user.id)).map((user) => user.id);

      expect(ours).toEqual(expect.arrayContaining([maya.id, sam.id]));
      expect(ours).not.toContain(alex.id);
      expect((await search(alex, maya.username))[0]?.id).toBe(maya.id);
    });

    it("hides profiles still on Make your profile", async () => {
      const ids = (await search(alex, "fr_")).map((user) => user.id);

      expect(ids).not.toContain(halfway.id);
      expect(ids).not.toContain(noProfile.id);
    });

    it("treats _ literally, not as a wildcard", async () => {
      expect(await search(alex, "fr_m")).toEqual([expect.objectContaining({ id: maya.id })]);
      expect(await search(alex, "frxm")).toEqual([]);
    });

    it("returns nothing for text no username could start with", async () => {
      expect(await search(alex, "may a")).toEqual([]);
      expect(await search(alex, "%")).toEqual([]);
    });

    it("shows only name, username and photo of non-friends", async () => {
      const [found] = await search(alex, maya.username);

      expect(found).toEqual({
        id: maya.id,
        username: maya.username,
        name: "Maya Test",
        photoKey: null,
        connection: "none",
        requestId: null,
      });
    });

    it("is rate-limited per user", async () => {
      const { app: limited } = testApp(
        db,
        mock,
        {},
        {
          userSearchLimiter: new FixedWindowLimiter(1, 60_000),
        },
      );
      const get = () =>
        limited.request("/v1/users/search?q=fr_", {
          headers: { authorization: `Bearer ${alex.token}` },
        });

      expect((await get()).status).toBe(200);
      expect((await get()).status).toBe(429);
    });
  });
});
