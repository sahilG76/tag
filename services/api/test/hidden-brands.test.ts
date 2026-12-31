import { randomUUID } from "node:crypto";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { FixedWindowLimiter } from "../src/rate-limit.js";
import { correctQuery } from "../src/search.js";
import { CatalogWords, loadWordList } from "../src/spelling.js";
import { mockProviders, type ProviderMock, testApp } from "./auth.js";
import { asApi, testDb } from "./db.js";

interface Person {
  id: string;
  token: string;
}

interface Card {
  id: string;
  title: string;
  image: unknown;
  available: boolean;
  tagged: boolean;
}

const hiddenSource = randomUUID();
const shownSource = randomUUID();
const saved = randomUUID();
const unsaved = randomUUID();
const other = randomUUID();
const word = "zephyrquilt";

describe("a hidden brand", () => {
  const db = testDb();
  let mock: ProviderMock;
  let app: ReturnType<typeof testApp>["app"];
  const emails: string[] = [];
  const refreshed: string[] = [];
  let me: Person;
  let friend: Person;
  let myBoard: string;
  let friendBoard: string;

  async function signIn(name: string): Promise<Person> {
    const email = `${randomUUID()}@hidden.test`;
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
    await db
      .insertInto("profiles")
      .values({
        user_id: id,
        username: `h_${id.replace(/-/g, "").slice(-12)}`,
        name,
        onboarding_step: "done",
      })
      .execute();
    return { id, token: res.headers.get("set-auth-token") ?? "" };
  }

  const call = (person: Person, method: string, path: string, body?: unknown) =>
    app.request(`/v1${path}`, {
      method,
      headers: { authorization: `Bearer ${person.token}`, "content-type": "application/json" },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });

  async function read<T>(person: Person, path: string): Promise<T> {
    const res = await call(person, "GET", path);
    expect(res.status).toBe(200);
    return (await res.json()) as T;
  }

  async function board(owner: Person, name: string, products: string[]): Promise<string> {
    const { id } = (await (await call(owner, "POST", "/boards", { name })).json()) as {
      id: string;
    };
    expect((await call(owner, "PATCH", `/boards/${id}`, { visibility: "friends" })).status).toBe(
      200,
    );
    for (const productId of products) {
      const res = await call(owner, "POST", "/tags", {
        productId,
        boardIds: [id],
        source: "explore",
      });
      expect(res.status).toBe(201);
    }
    return id;
  }

  const setHidden = (hidden: boolean) =>
    db
      .updateTable("sources")
      .set({ hidden_at: hidden ? new Date() : null })
      .where("id", "=", hiddenSource)
      .execute();

  async function exploreIds() {
    const ids: string[] = [];
    let query = "?limit=50";
    for (;;) {
      const page = await read<{ products: Card[]; nextCursor: string | null }>(
        me,
        `/explore${query}`,
      );
      ids.push(...page.products.map((product) => product.id));
      if (!page.nextCursor) return ids;
      query = `?limit=50&cursor=${page.nextCursor}`;
    }
  }

  const search = (sort: string) =>
    read<{ products: Card[]; total: number }>(me, `/search?q=${word}&sort=${sort}`);

  const feedProducts = async () =>
    (await read<{ cards: { kind: string; items: { product: Card }[] }[] }>(me, "/feed")).cards.map(
      (card) => ({ kind: card.kind, ids: card.items.map((item) => item.product.id) }),
    );

  const everything = async () => ({
    explore: (await exploreIds())
      .filter((id) => ([saved, unsaved, other] as string[]).includes(id))
      .sort(),
    search: await search("newest"),
    relevance: await search("relevance"),
    count: await read(me, `/search/count?q=${word}`),
    feed: await feedProducts(),
    tags: await read(me, "/me/tags"),
    board: await read(me, `/boards/${myBoard}`),
    friendBoard: await read(me, `/boards/${friendBoard}`),
    product: await read(me, `/products/${saved}`),
    unsaved: await read(me, `/products/${unsaved}`),
    out: (await call(me, "GET", `/out/${saved}?s=detail`)).headers.get("location"),
  });

  beforeAll(async () => {
    mock = await mockProviders();
    ({ app } = testApp(
      db,
      mock,
      {},
      {
        devRoutes: true,
        searchLimiter: new FixedWindowLimiter(1000, 60_000),
        refreshProduct: async (id: string) => {
          refreshed.push(id);
          return "refreshed" as const;
        },
      },
    ));
    await db
      .insertInto("sources")
      .values([
        { id: hiddenSource, kind: "shopify", name: "Hidden", domain: `${hiddenSource}.example` },
        { id: shownSource, kind: "shopify", name: "Shown", domain: `${shownSource}.example` },
      ])
      .execute();
    const product = (id: string, source_id: string, title: string) => ({
      id,
      source_id,
      external_id: id,
      handle: "coat",
      title,
      store_name: source_id === hiddenSource ? "Hidden Store" : "Shown Store",
      url: `https://${source_id}.example/coat`,
      price_cents: 1000,
      currency: "USD",
      image_key: `p/${id}`,
      image_w: 1080,
      image_h: 1350,
      blurhash: "LEHV6nWB2yk8pyo0adR*.7kCMdnj",
      refreshed_at: new Date(),
    });
    await db
      .insertInto("products")
      .values([
        product(saved, hiddenSource, `${word} saved wobblefern`),
        product(unsaved, hiddenSource, `${word} unsaved`),
        product(other, shownSource, `${word} other`),
      ])
      .execute();
    await db
      .insertInto("product_images")
      .values({ product_id: saved, position: 1, key: `p/${saved}-extra`, w: 9, h: 9 })
      .execute();
    me = await signIn("Viewer");
    friend = await signIn("Friend");
    const [user_a, user_b] = [me.id, friend.id].sort() as [string, string];
    await db.insertInto("friendships").values({ user_a, user_b }).execute();
    myBoard = await board(me, "Mine", [saved]);
    friendBoard = await board(friend, "Theirs", [saved, other]);
    await board(friend, "Only hidden", [unsaved]);
  });

  beforeEach(async () => {
    refreshed.length = 0;
    await setHidden(true);
  });

  afterAll(async () => {
    await db.deleteFrom("user").where("email", "in", emails).execute();
    const ids = [saved, unsaved, other];
    await db.deleteFrom("clicks").where("product_id", "in", ids).execute();
    await db.deleteFrom("search_queries").where("query", "like", `%${word}%`).execute();
    await db.deleteFrom("products").where("id", "in", ids).execute();
    await db.deleteFrom("sources").where("id", "in", [hiddenSource, shownSource]).execute();
    mock.restore();
    await db.destroy();
  });

  it("is left out of Explore, also on a page ranked before it was hidden", async () => {
    await setHidden(false);
    const ranked = await read<{ products: Card[]; nextCursor: string | null }>(
      me,
      "/explore?limit=1",
    );
    await setHidden(true);

    const rest = ranked.nextCursor
      ? await read<{ products: Card[] }>(me, `/explore?limit=50&cursor=${ranked.nextCursor}`)
      : { products: [] };
    for (const ids of [rest.products.map((card) => card.id), await exploreIds()]) {
      expect(ids).not.toContain(unsaved);
      expect(ids).not.toContain(saved);
    }
  });

  it.each(["relevance", "newest", "price_asc", "price_desc"])(
    "is left out of search by %s and its total",
    async (sort) => {
      const page = await search(sort);
      expect(page.products.map((card) => card.id)).toEqual([other]);
      expect(page.total).toBe(1);
    },
  );

  it("is left out of the search count", async () => {
    expect(await read(me, `/search/count?q=${word}`)).toEqual({ count: 1 });
  });

  it("is left out of popular searches and spelling corrections", async () => {
    await db
      .insertInto("search_queries")
      .values({
        query: `${word} wobblefern`,
        day: new Date(new Date().setUTCHours(0, 0, 0, 0)),
        searches: 1_000_000,
      })
      .execute();
    const popular = async () =>
      (await read<{ popular: string[] }>(me, "/search/suggestions")).popular;
    const correct = async () => {
      const words = new CatalogWords(() => loadWordList(asApi(db)), 60_000);
      return correctQuery(asApi(db), words, "wobblefren", "text");
    };

    expect(await popular()).not.toContain(`${word} wobblefern`);
    expect(await correct()).toBeNull();
    await setHidden(false);
    expect(await popular()).toContain(`${word} wobblefern`);
    expect(await correct()).toBe("wobblefern");
  });

  it("is left out of the Friends feed, with cards of only its products", async () => {
    const cards = await feedProducts();
    expect(cards.filter((card) => card.kind === "friend")).toEqual([
      { kind: "friend", ids: [other] },
    ]);
    expect(cards.filter((card) => card.kind === "shared_board")).toEqual([
      { kind: "shared_board", ids: [other] },
    ]);
  });

  it("stays in Tags and boards, unavailable and without a photo", async () => {
    const gone = { id: saved, image: null, available: false };
    const { tags } = await read<{ tags: { product: Card }[] }>(me, "/me/tags");
    expect(tags.map((tag) => tag.product)).toEqual([expect.objectContaining(gone)]);

    const mine = await read<{
      board: { tagCount: number; cover: unknown[] };
      items: { product: Card }[];
    }>(me, `/boards/${myBoard}`);
    expect(mine.board).toMatchObject({ tagCount: 1, cover: [] });
    expect(mine.items.map((item) => item.product)).toEqual([expect.objectContaining(gone)]);

    const theirs = await read<{ items: { product: Card }[] }>(me, `/boards/${friendBoard}`);
    expect(theirs.items.map((item) => item.product)).toEqual(
      expect.arrayContaining([
        expect.objectContaining(gone),
        expect.objectContaining({ id: other, available: true }),
      ]),
    );
  });

  it("has a product page with no photos, no store link and no refresh", async () => {
    await db
      .updateTable("products")
      .set({ refreshed_at: null })
      .where("id", "in", [saved, unsaved])
      .execute();
    for (const id of [saved, unsaved]) {
      expect(await read(me, `/products/${id}`)).toMatchObject({
        available: false,
        image: null,
        extraImages: [],
        hasStoreLink: false,
        outPath: `/v1/out/${id}?s=detail`,
      });
      const out = await call(me, "GET", `/out/${id}?s=detail`);
      expect(out.status).toBe(404);
      expect(out.headers.get("location")).toBeNull();
    }
    expect(refreshed).toEqual([]);
    const jobs = await db
      .selectFrom("jobs")
      .select("payload")
      .where("kind", "=", "refresh_product")
      .execute();
    expect(JSON.stringify(jobs)).not.toContain(saved);
    await db
      .updateTable("products")
      .set({ refreshed_at: new Date() })
      .where("id", "in", [saved, unsaved])
      .execute();
  });

  it("can't be saved", async () => {
    const res = await call(me, "POST", "/tags", {
      productId: unsaved,
      boardIds: [],
      source: "explore",
    });
    expect(res.status).toBe(422);
    expect(await res.json()).toEqual({ error: "product_unavailable" });
  });

  it("comes back exactly as it was when shown again", async () => {
    await setHidden(false);
    const before = await everything();
    expect(before.search.total).toBe(3);
    expect(before.out).toBe(`https://${hiddenSource}.example/coat`);
    await setHidden(true);
    expect(await everything()).not.toEqual(before);
    await setHidden(false);
    expect(await everything()).toEqual(before);
  });
});
