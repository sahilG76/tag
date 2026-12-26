import { randomUUID } from "node:crypto";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { FixedWindowLimiter } from "../src/rate-limit.js";
import { mockProviders, type ProviderMock, testApp } from "./auth.js";
import { testDb } from "./db.js";

const sourceId = randomUUID();
const [shirt, blouse, jacket, lamp, unsaved] = Array.from({ length: 5 }, () => randomUUID()) as [
  string,
  string,
  string,
  string,
  string,
];

interface Account {
  id: string;
  token: string;
}

interface Results {
  tags: { id: string; product: { id: string }; boards: { name: string }[] }[];
  boards: { id: string; name: string; tagCount: number }[];
}

describe("GET /v1/me/search", () => {
  const db = testDb();
  let mock: ProviderMock;
  let app: ReturnType<typeof testApp>["app"];
  const emails: string[] = [];
  let me: Account;
  let friend: Account;

  async function signIn(label: string): Promise<Account> {
    const email = `${label}.${randomUUID()}@profile-search.test`;
    emails.push(email);
    const res = await app.request("/api/auth/sign-in/social", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        provider: "google",
        idToken: { token: await mock.googleIdToken({ email }) },
      }),
    });
    const user = await db
      .selectFrom("user")
      .select("id")
      .where("email", "=", email)
      .executeTakeFirstOrThrow();
    return { id: user.id, token: res.headers.get("set-auth-token") ?? "" };
  }

  function call(account: Account, method: string, path: string, body?: unknown) {
    const headers = { authorization: `Bearer ${account.token}` };
    if (body === undefined) return app.request(`/v1${path}`, { method, headers });
    return app.request(`/v1${path}`, {
      method,
      headers: { ...headers, "content-type": "application/json" },
      body: JSON.stringify(body),
    });
  }

  async function createBoard(account: Account, name: string) {
    const res = await call(account, "POST", "/boards", { name });
    expect(res.status).toBe(201);
    return ((await res.json()) as { id: string }).id;
  }

  async function tag(account: Account, productId: string, boardIds: string[] = []) {
    const res = await call(account, "POST", "/tags", { productId, boardIds, source: "explore" });
    expect(res.status).toBe(201);
  }

  async function search(q: string, account = me) {
    const res = await call(account, "GET", `/me/search?${new URLSearchParams({ q })}`);
    expect(res.status).toBe(200);
    const results = (await res.json()) as Results;
    return {
      results,
      products: results.tags.map((found) => found.product.id),
      boards: results.boards.map((board) => board.name),
    };
  }

  async function clearUserData() {
    const ids = [me.id, friend.id];
    await db.deleteFrom("boards").where("owner_id", "in", ids).execute();
    await db.deleteFrom("tags").where("user_id", "in", ids).execute();
  }

  beforeAll(async () => {
    mock = await mockProviders();
    ({ app } = testApp(db, mock));
    await db
      .insertInto("sources")
      .values({ id: sourceId, kind: "shopify", name: "Profile", domain: `${sourceId}.example` })
      .execute();
    const product = (id: string, title: string, brand: string | null) => ({
      id,
      source_id: sourceId,
      external_id: id,
      title,
      brand,
      store_name: "Zanzibarrow Store",
      url: `https://profile.example/${id}`,
      price_cents: 1000,
      currency: "USD",
      availability: "available" as const,
    });
    await db
      .insertInto("products")
      .values([
        product(shirt, "Quillmere Camp Shirt", "J.Vexford"),
        product(blouse, "Quillmere Blouse", "Séraphinelle"),
        product(jacket, "Down Jacket 100% Wool", null),
        product(lamp, "Desk Lamp", "Bramwickle"),
        product(unsaved, "Quillmere Unsaved Scarf", "Bramwickle"),
      ])
      .execute();
    me = await signIn("me");
    friend = await signIn("friend");
  });

  beforeEach(clearUserData);

  afterAll(async () => {
    await clearUserData();
    await db.deleteFrom("user").where("email", "in", emails).execute();
    await db.deleteFrom("products").where("source_id", "=", sourceId).execute();
    await db.deleteFrom("sources").where("id", "=", sourceId).execute();
    mock.restore();
    await db.destroy();
  });

  it("finds boards by name and Tags by title, newest first, with where each lives", async () => {
    const board = await createBoard(me, "Quillmere summer");
    await createBoard(me, "Desk setup");
    await tag(me, shirt, [board]);
    await tag(me, blouse);
    await tag(me, lamp);

    const { results, products, boards } = await search("quillmere");
    expect(products).toEqual([blouse, shirt]);
    expect(results.tags[1]?.boards).toEqual([{ id: board, name: "Quillmere summer" }]);
    expect(boards).toEqual(["Quillmere summer"]);
    expect(results.boards[0]).toMatchObject({ id: board, tagCount: 1 });
  });

  it("lists the most recently changed board first", async () => {
    const older = await createBoard(me, "Quillmere one");
    await createBoard(me, "Quillmere two");
    await tag(me, shirt, [older]);
    expect((await search("quillmere")).boards).toEqual(["Quillmere one", "Quillmere two"]);
  });

  it("needs every word, in the title or the brand, and matches parts of words", async () => {
    await tag(me, shirt);
    await tag(me, blouse);
    expect((await search("vexford quill")).products).toEqual([shirt]);
    expect((await search("quillmere lamp")).products).toEqual([]);
    expect((await search("mere cam")).products).toEqual([shirt]);
    expect((await search("merecampsh")).products).toEqual([]);
    expect((await search("zanzibarrow")).products).toEqual([]);
  });

  it("ignores case, accents and punctuation", async () => {
    await tag(me, shirt);
    await tag(me, blouse);
    await createBoard(me, "Café looks 🌴");
    expect((await search("SERAPHINELLE")).products).toEqual([blouse]);
    expect((await search("jvexford")).products).toEqual([shirt]);
    expect((await search("cafe")).boards).toEqual(["Café looks 🌴"]);
    expect((await search("CAFÉ 🌴")).boards).toEqual(["Café looks 🌴"]);
  });

  it("finds hyphenated words written apart, and the other way round", async () => {
    for (const name of ["Off White", "Off-White", "V Neck", "V-Neck", "Luv necklaces"]) {
      await createBoard(me, name);
    }
    for (const q of ["off-white", "off white", "OFF–WHITE"]) {
      expect((await search(q)).boards.sort()).toEqual(["Off White", "Off-White"]);
    }
    expect((await search("v-neck")).boards.sort()).toEqual(["V Neck", "V-Neck"]);
    expect((await search("v neck")).boards).toEqual(expect.arrayContaining(["V Neck", "V-Neck"]));
  });

  it("skips words of only punctuation next to a real one", async () => {
    await createBoard(me, "Linen Shirt");
    for (const q of ["linen - shirt", "linen & shirt", "+ linen | shirt"]) {
      expect((await search(q)).boards).toEqual(["Linen Shirt"]);
    }
    expect((await search("linen 🌴")).boards).toEqual([]);
  });

  it.each(["हिन्दी किताब", "เสื้อผ้า", "น้ำ", "தமிழ்", "ガーデン", "עִבְרִית", "Ångström Türkçe"])(
    "finds %s as typed, and by its first word",
    async (name) => {
      await createBoard(me, name);
      await createBoard(me, "Desk setup");
      expect((await search(name)).boards).toEqual([name]);
      expect((await search(name.normalize("NFD"))).boards).toEqual([name]);
      expect((await search(name.split(" ")[0] as string)).boards).toEqual([name]);
    },
  );

  it("takes wildcards literally", async () => {
    await tag(me, jacket);
    await tag(me, lamp);
    expect((await search("%")).products).toEqual([jacket]);
    expect((await search("_")).products).toEqual([]);
  });

  it("corrects a misspelled word only when nothing matches as typed", async () => {
    await tag(me, shirt);
    await tag(me, lamp);
    expect((await search("quilmere")).products).toEqual([shirt]);
    expect((await search("quilmere bramwikcle")).products).toEqual([]);
    await createBoard(me, "Quilmere");
    const typed = await search("quilmere");
    expect(typed.boards).toEqual(["Quilmere"]);
    expect(typed.products).toEqual([]);
  });

  it("never swaps a catalog word for a similar one", async () => {
    await tag(me, lamp);
    expect((await search("camp")).products).toEqual([]);
  });

  it("only ever finds the viewer's own boards and Tags", async () => {
    await tag(friend, shirt, [await createBoard(friend, "Quillmere theirs")]);
    expect((await search("quillmere")).results).toEqual({ tags: [], boards: [] });
    expect((await search("quillmere", friend)).products).toEqual([shirt]);
  });

  it("needs a session and a query", async () => {
    expect((await app.request("/v1/me/search?q=linen")).status).toBe(401);
    expect((await call(me, "GET", "/me/search?q=%20")).status).toBe(400);
    expect((await call(me, "GET", `/me/search?q=${"a".repeat(101)}`)).status).toBe(400);
  });

  it("limits searches per user", async () => {
    const { app: limited } = testApp(
      db,
      mock,
      {},
      { profileSearchLimiter: new FixedWindowLimiter(1, 60_000) },
    );
    const ask = (account: Account) =>
      limited.request("/v1/me/search?q=linen", {
        headers: { authorization: `Bearer ${account.token}` },
      });
    expect((await ask(me)).status).toBe(200);
    const refused = await ask(me);
    expect(refused.status).toBe(429);
    expect(Number(refused.headers.get("Retry-After"))).toBeGreaterThan(0);
    expect((await ask(friend)).status).toBe(200);
  });
});
