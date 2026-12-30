import { randomUUID } from "node:crypto";
import { sql } from "kysely";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { DailyKeySet, FixedWindowLimiter } from "../src/rate-limit.js";
import { nextCursor } from "../src/routes/search.js";
import { normalizeQuery } from "../src/search.js";
import { mockProviders, type ProviderMock, testApp } from "./auth.js";
import { testDb } from "./db.js";

const id = (n: number) => `01900000-0000-7000-8000-00000042${String(n).padStart(4, "0")}`;
const sourceId = id(1);
const shirt = id(101);
const dress = id(102);
const coat = id(103);
const tote = id(104);
const scarf = id(105);
const loaferA = id(111);
const loaferB = id(112);
const styleLabel = id(201);
const renamedLabel = id(202);
const tasteA = id(211);
const tasteB = id(212);
const labelIds = [styleLabel, renamedLabel, tasteA, tasteB];
const productIds = [shirt, dress, coat, tote, scarf, loaferA, loaferB];
const word = "quillfeather";
const photo = { image_key: "products/search", image_w: 1080, image_h: 1350 };

type Card = { id: string; tagged: boolean; priceCents: number | null };
type Results = { products: Card[]; total: number; nextCursor: string | null };

describe("search routes", () => {
  const db = testDb();
  let mock: ProviderMock;
  let app: ReturnType<typeof testApp>["app"];
  const emails: string[] = [];
  let bearer: string;
  let userId: string;
  let others: string[];

  async function signIn(email: string) {
    emails.push(email);
    const res = await app.request("/api/auth/sign-in/social", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        provider: "google",
        idToken: { token: await mock.googleIdToken({ email }) },
      }),
    });
    const token = res.headers.get("set-auth-token") ?? "";
    const user = await db
      .selectFrom("user")
      .select("id")
      .where("email", "=", email)
      .executeTakeFirstOrThrow();
    return { token, id: user.id };
  }

  const get = (path: string, token = bearer) =>
    app.request(path, { headers: { authorization: `Bearer ${token}` } });

  async function search(params: Record<string, string>, token = bearer) {
    const res = await get(`/v1/search?${new URLSearchParams(params)}`, token);
    expect(res.status).toBe(200);
    return (await res.json()) as Results;
  }

  async function count(params: Record<string, string>) {
    const res = await get(`/v1/search/count?${new URLSearchParams(params)}`);
    expect(res.status).toBe(200);
    return ((await res.json()) as { count: number }).count;
  }

  const deleteStoredQueries = () =>
    db
      .deleteFrom("search_queries")
      .where((eb) =>
        eb.or([
          eb("query", "like", `%${word}%`),
          eb("query", "like", "%velvet%"),
          eb("query", "like", "%brindlewick%"),
          eb("query", "like", "%quilfeather%"),
          eb("query", "in", ["gossamerish", "gossamerih", "brambleton", "thornwick"]),
        ]),
      )
      .execute();

  const ids = (results: Results) => results.products.map((product) => product.id);

  async function setTaste(scores: Record<string, number>) {
    await db.deleteFrom("user_taste").where("user_id", "=", userId).execute();
    await db
      .insertInto("user_taste")
      .values(
        Object.entries(scores).map(([dim_id, score]) => ({
          user_id: userId,
          dim: "label" as const,
          dim_id,
          score,
        })),
      )
      .execute();
  }

  beforeAll(async () => {
    await deleteStoredQueries();
    mock = await mockProviders();
    ({ app } = testApp(
      db,
      mock,
      {},
      { searchLimiter: new FixedWindowLimiter(10_000, 60_000), devRoutes: true },
    ));
    ({ token: bearer, id: userId } = await signIn("search-test@example.com"));
    others = [
      (await signIn("search-test-2@example.com")).token,
      (await signIn("search-test-3@example.com")).token,
    ];

    await db
      .insertInto("sources")
      .values({ id: sourceId, kind: "shopify", name: "Search Test", domain: "search.example" })
      .execute();
    await db
      .insertInto("labels")
      .values([
        {
          id: styleLabel,
          slug: "st-gossamer",
          name: "Gossamerish",
          kind: "style",
          status: "visible",
        },
        {
          id: renamedLabel,
          slug: "st-renamed",
          name: "Brambleton",
          kind: "style",
          status: "hidden",
        },
        { id: tasteA, slug: "st-taste-a", name: "Taste A", kind: "style", status: "proposed" },
        { id: tasteB, slug: "st-taste-b", name: "Taste B", kind: "style", status: "proposed" },
      ])
      .execute();
    const product = (
      productId: string,
      title: string,
      price: number,
      department: string[],
      extra: {
        listed?: boolean;
        label_ids?: string[];
        brand?: string;
        product_type?: string;
        colors?: string[];
      } = {},
    ) => ({
      id: productId,
      source_id: sourceId,
      external_id: productId,
      title,
      brand: extra.brand ?? "Marlow",
      store_name: "Search Test Supply",
      url: `https://search.example/${productId}`,
      price_cents: price,
      currency: "USD",
      department,
      listed: extra.listed ?? true,
      label_ids: extra.label_ids ?? [],
      product_type: extra.product_type ?? "",
      colors: extra.colors ?? [],
      ...photo,
    });
    await db
      .insertInto("products")
      .values([
        product(shirt, `${word} Linen Shirt`, 4500, ["men"], {
          label_ids: [styleLabel],
          product_type: "Shirts",
          colors: ["black"],
        }),
        product(dress, `${word} Linen Dress`, 12000, ["women"], {
          brand: "Ostra",
          colors: ["black", "white"],
        }),
        product(coat, `${word} Wool Coat`, 25000, ["unisex"], {
          label_ids: [renamedLabel],
          colors: ["red"],
        }),
        product(tote, `${word} Canvas Tote`, 7500, ["men", "women"]),
        product(scarf, `${word} Hidden Scarf`, 3000, ["men"], { listed: false, colors: ["black"] }),
        product(loaferA, "Velvetine Tiebreak Loafer", 9000, ["men"], { label_ids: [tasteA] }),
        product(loaferB, "Velvetine Tiebreak Loafer", 9000, ["men"], { label_ids: [tasteB] }),
      ])
      .execute();
    await sql`
      update products set first_seen_at = now() - make_interval(days => age.days)
      from (values (${shirt}::uuid, 40), (${dress}::uuid, 30), (${coat}::uuid, 20), (${tote}::uuid, 10))
        as age(id, days)
      where products.id = age.id
    `.execute(db);
    await db
      .insertInto("product_labels")
      .values([
        { product_id: loaferA, label_id: tasteA, weight: 0.9, label_version: 1 },
        { product_id: loaferB, label_id: tasteB, weight: 0.9, label_version: 1 },
      ])
      .execute();
    await db
      .insertInto("tags")
      .values({ user_id: userId, product_id: dress, source: "search" })
      .execute();
  });

  afterAll(async () => {
    await db.deleteFrom("tags").where("user_id", "=", userId).execute();
    await db.deleteFrom("user_taste").where("user_id", "=", userId).execute();
    await db.deleteFrom("user").where("email", "in", emails).execute();
    await db.deleteFrom("product_labels").where("product_id", "in", productIds).execute();
    await db.deleteFrom("products").where("source_id", "=", sourceId).execute();
    await db.deleteFrom("labels").where("id", "in", labelIds).execute();
    await db.deleteFrom("sources").where("id", "=", sourceId).execute();
    await deleteStoredQueries();
    await db.destroy();
  });

  it("needs a session", async () => {
    expect((await app.request(`/v1/search?q=${word}`)).status).toBe(401);
    expect((await app.request(`/v1/search/count?q=${word}`)).status).toBe(401);
    expect((await app.request("/v1/search/suggestions")).status).toBe(401);
  });

  it("matches listed products only, with tagged for the viewer", async () => {
    const results = await search({ q: word });
    expect(ids(results).sort()).toEqual([shirt, dress, coat, tote].sort());
    expect(results.total).toBe(4);
    expect(results.nextCursor).toBeNull();
    const tagged = results.products.filter((product) => product.tagged).map((p) => p.id);
    expect(tagged).toEqual([dress]);
  });

  it("matches brand, store, product type and label names", async () => {
    expect(ids(await search({ q: `${word} ostra` }))).toEqual([dress]);
    expect(ids(await search({ q: `${word} shirts` }))).toEqual([shirt]);
    expect(ids(await search({ q: "gossamerish" }))).toEqual([shirt]);
    expect(await count({ q: `${word} "search test supply"` })).toBe(4);
  });

  it("tolerates typos", async () => {
    expect(ids(await search({ q: "quilfeather" })).sort()).toEqual(
      [shirt, dress, coat, tote].sort(),
    );
    expect(ids(await search({ q: "gossamerih" }))).toEqual([shirt]);
    expect(ids(await search({ q: "velvetin" })).sort()).toEqual([loaferA, loaferB].sort());
  });

  it("keeps label names current when a label is renamed or retired", async () => {
    expect(ids(await search({ q: "brambleton" }))).toEqual([coat]);
    await db
      .updateTable("labels")
      .set({ name: "Thornwick" })
      .where("id", "=", renamedLabel)
      .execute();
    expect(ids(await search({ q: "brambleton" }))).toEqual([]);
    expect(ids(await search({ q: "thornwick" }))).toEqual([coat]);
    await db
      .updateTable("labels")
      .set({ status: "retired" })
      .where("id", "=", renamedLabel)
      .execute();
    expect(ids(await search({ q: "thornwick" }))).toEqual([]);
  });

  it("keeps the search text current when the pipeline changes a product", async () => {
    await db
      .updateTable("products")
      .set({ title: `${word} Canvas Satchel` })
      .where("id", "=", tote)
      .execute();
    expect(ids(await search({ q: `${word} satchel` }))).toEqual([tote]);
    expect(ids(await search({ q: `${word} tote` }))).toEqual([]);
    await db
      .updateTable("products")
      .set({ title: `${word} Canvas Tote` })
      .where("id", "=", tote)
      .execute();
  });

  describe("a listed product without a photo", () => {
    const pending = randomUUID();
    const query = "wrenfallow";
    const noPhoto = { image_key: null, image_w: null, image_h: null };
    const setPhoto = (image: { [K in keyof typeof photo]: (typeof photo)[K] | null }) =>
      db.updateTable("products").set(image).where("id", "=", pending).execute();
    const popular = async () =>
      ((await (await get("/v1/search/suggestions")).json()) as { popular: string[] }).popular;

    beforeAll(async () => {
      await db
        .insertInto("products")
        .values({
          id: pending,
          source_id: sourceId,
          external_id: pending,
          title: "Wrenfallow Quilted Vest",
          brand: "Marlow",
          store_name: "Search Test Supply",
          url: "https://search.example/pending",
          price_cents: 6000,
          currency: "USD",
          department: ["women"],
          colors: ["green"],
        })
        .execute();
      await db
        .insertInto("search_queries")
        .values({ query, day: sql<Date>`date_trunc('day', now(), 'UTC')`, searches: 9000 })
        .execute();
    });

    beforeEach(() => setPhoto(noPhoto));

    afterAll(async () => {
      await db.deleteFrom("search_queries").where("query", "=", query).execute();
    });

    it.each(["relevance", "price_asc", "price_desc", "newest"])(
      "is left out of %s results and totals until its photo is set",
      async (sort) => {
        const params = { q: query, sort };
        expect(await search(params)).toEqual({ products: [], total: 0, nextCursor: null });
        await setPhoto(photo);
        const results = await search(params);
        expect(ids(results)).toEqual([pending]);
        expect(results.total).toBe(1);
      },
    );

    it.each(["image_key", "image_w", "image_h"])(
      "is left out while %s is missing",
      async (part) => {
        await setPhoto({ ...photo, [part]: null });
        expect(ids(await search({ q: query }))).toEqual([]);
        expect(await count({ q: query })).toBe(0);
      },
    );

    it("is left out of the count, with and without filters", async () => {
      const filters = { q: query, dept: "women", color: "green", price: "50_100" };
      expect(await count({ q: query })).toBe(0);
      expect(await count(filters)).toBe(0);
      await setPhoto(photo);
      expect(await count({ q: query })).toBe(1);
      expect(await count(filters)).toBe(1);
    });

    it("is no reason to suggest a popular query", async () => {
      expect(await popular()).not.toContain(query);
      await setPhoto(photo);
      expect(await popular()).toContain(query);
    });

    it("doesn't keep a misspelled search from being corrected", async () => {
      await db
        .updateTable("products")
        .set({ title: "Qiullfaethernok Quilted Vest" })
        .where("id", "=", pending)
        .execute();
      expect(ids(await search({ q: "qiullfaether" })).sort()).toEqual(
        [shirt, dress, coat, tote].sort(),
      );
      await db
        .updateTable("products")
        .set({ title: "Wrenfallow Quilted Vest" })
        .where("id", "=", pending)
        .execute();
    });

    it("still shows on the board, page and Profile search of someone who tagged it", async () => {
      const post = async (path: string, body: unknown) => {
        const res = await app.request(path, {
          method: "POST",
          headers: { authorization: `Bearer ${bearer}`, "content-type": "application/json" },
          body: JSON.stringify(body),
        });
        expect(res.status).toBe(201);
        return (await res.json()) as { id: string };
      };
      await db
        .insertInto("profiles")
        .values({ user_id: userId, username: "search.pending", name: "Search Pending" })
        .execute();
      const board = await post("/v1/boards", { name: "Pending" });
      await post("/v1/tags", { productId: pending, boardIds: [board.id], source: "search" });
      for (const path of [
        `/v1/boards/${board.id}`,
        `/v1/products/${pending}`,
        "/v1/me/tags",
        `/v1/me/search?q=${query}`,
      ]) {
        const res = await get(path);
        expect(res.status, path).toBe(200);
        expect(await res.text(), path).toContain(pending);
      }
      expect(ids(await search({ q: query }))).toEqual([]);
    });
  });

  it.each(["relevance", "price_asc", "price_desc", "newest"])(
    "leaves sold-out products out of %s results, totals and the count",
    async (sort) => {
      const setAvailability = (availability: "available" | "unavailable") =>
        db.updateTable("products").set({ availability }).where("id", "=", coat).execute();
      await setAvailability("unavailable");
      const results = await search({ q: word, sort });
      expect(ids(results).sort()).toEqual([shirt, dress, tote].sort());
      expect(results.total).toBe(3);
      expect(await count({ q: word })).toBe(3);
      await setAvailability("available");
      expect(ids(await search({ q: word, sort }))).toContain(coat);
    },
  );

  it("leaves out prices not in US dollars only while a price filter is on", async () => {
    await db.updateTable("products").set({ currency: "GBP" }).where("id", "=", tote).execute();
    for (const price of [
      { price: "50_100" },
      { price_min: "7000", price_max: "8000" },
      { price_max: "7500" },
      { price_min: "7500" },
    ] as Record<string, string>[]) {
      const results = await search({ q: word, ...price });
      expect(ids(results)).not.toContain(tote);
      expect(results.total).toBe(await count({ q: word, ...price }));
    }
    for (const sort of ["relevance", "price_asc", "price_desc", "newest"]) {
      expect(ids(await search({ q: word, sort }))).toContain(tote);
    }
    expect(await count({ q: word })).toBe(4);
    await db.updateTable("products").set({ currency: "USD" }).where("id", "=", tote).execute();
    expect(ids(await search({ q: word, price: "50_100" }))).toEqual([tote]);
  });

  describe("lookalike words", () => {
    const query = "marlenfold";
    const real = Array.from({ length: 5 }, () => randomUUID() as string);
    const lookalike = randomUUID();
    const sorts = ["relevance", "price_asc", "price_desc", "newest"];

    beforeAll(async () => {
      await db
        .insertInto("products")
        .values(
          [...real, lookalike].map((productId, i) => ({
            id: productId,
            source_id: sourceId,
            external_id: productId,
            title: productId === lookalike ? "Marlenfolk Satchel" : "Marlenfold Satchel",
            brand: `Lookalike Brand ${i}`,
            store_name: "Search Test Supply",
            url: `https://search.example/${productId}`,
            price_cents: 5000,
            currency: "USD",
            colors: [i === 0 ? "orange" : "yellow"],
            ...photo,
          })),
        )
        .execute();
    });

    it.each(sorts)("are left out of %s when enough products have the word", async (sort) => {
      const results = await search({ q: query, sort });
      expect(ids(results).sort()).toEqual([...real].sort());
      expect(results.total).toBe(5);
      expect(await count({ q: query })).toBe(5);
    });

    it("stay out when a filter leaves few results", async () => {
      expect(ids(await search({ q: query, color: "orange", sort: "newest" }))).toEqual([real[0]]);
      expect(await count({ q: query, color: "orange" })).toBe(1);
    });

    it.each(sorts)("still find a misspelled word by %s", async (sort) => {
      const results = await search({ q: "marlenfld", sort });
      expect(ids(results)).toEqual(expect.arrayContaining(real));
      expect(results.total).toBe(await count({ q: "marlenfld" }));
    });

    it("fill in only for the misspelled word of a query", async () => {
      expect(ids(await search({ q: `${query} satchl`, sort: "newest" })).sort()).toEqual(
        [...real].sort(),
      );
    });

    it("are used when too few products have the word", async () => {
      const show = (listed: boolean) =>
        db
          .updateTable("products")
          .set({ listed })
          .where("id", "=", real[0] as string)
          .execute();
      await show(false);
      expect(ids(await search({ q: query, sort: "newest" })).sort()).toEqual(
        [...real.slice(1), lookalike].sort(),
      );
      await show(true);
    });
  });

  it("filters by any of the picked departments", async () => {
    expect(ids(await search({ q: word, dept: "men" })).sort()).toEqual([shirt, tote].sort());
    expect(ids(await search({ q: word, dept: "women,unisex" })).sort()).toEqual(
      [dress, coat, tote].sort(),
    );
    expect((await get(`/v1/search?q=${word}&dept=kids`)).status).toBe(400);
  });

  it("filters by any of the picked colors, never matching products without one", async () => {
    expect(ids(await search({ q: word, color: "black" })).sort()).toEqual([shirt, dress].sort());
    expect(ids(await search({ q: word, color: "white,red" })).sort()).toEqual([dress, coat].sort());
    expect(ids(await search({ q: word, color: "black,white", dept: "men" }))).toEqual([shirt]);
    expect(ids(await search({ q: word, color: "green" }))).toEqual([]);
    for (const color of ["teal", "black,", "Black", ""]) {
      expect((await get(`/v1/search?q=${word}&color=${color}`)).status).toBe(400);
      expect((await get(`/v1/search/count?q=${word}&color=${color}`)).status).toBe(400);
    }
  });

  it("pages and corrects spelling the same with a color", async () => {
    const all = ids(await search({ q: word, color: "black,red" }));
    const first = await search({ q: word, color: "black,red", limit: "2" });
    const second = await search({
      q: word,
      color: "black,red",
      limit: "2",
      cursor: first.nextCursor ?? "",
    });
    expect([...ids(first), ...ids(second)]).toEqual(all);
    expect([first.total, second.total, second.nextCursor]).toEqual([3, 3, null]);
    expect(ids(await search({ q: "qiullfaether", color: "red" }))).toEqual([coat]);
    expect(await count({ q: "qiullfaether", color: "red" })).toBe(1);
  });

  it("filters by a price range or a preset", async () => {
    expect(ids(await search({ q: word, price_min: "5000", price_max: "12000" })).sort()).toEqual(
      [dress, tote].sort(),
    );
    expect(ids(await search({ q: word, price_min: "12001" })).sort()).toEqual([coat]);
    expect(ids(await search({ q: word, price: "under_50" }))).toEqual([shirt]);
    expect(ids(await search({ q: word, price: "50_100" }))).toEqual([tote]);
    expect(ids(await search({ q: word, price: "100_200" }))).toEqual([dress]);
    expect(ids(await search({ q: word, price: "200_plus" }))).toEqual([coat]);
  });

  it("rejects a preset with a range, and a minimum above the maximum", async () => {
    const both = await get(`/v1/search?q=${word}&price=under_50&price_min=100`);
    expect(both.status).toBe(400);
    expect(await both.json()).toMatchObject({
      error: "invalid_request",
      issues: [{ path: "price" }],
    });
    const inverted = await get(`/v1/search/count?q=${word}&price_min=500&price_max=100`);
    expect(inverted.status).toBe(400);
    expect((await get("/v1/search?q=%20%20")).status).toBe(400);
  });

  it("sorts by price up, price down and newest", async () => {
    expect(ids(await search({ q: word, sort: "price_asc" }))).toEqual([shirt, tote, dress, coat]);
    expect(ids(await search({ q: word, sort: "price_desc" }))).toEqual([coat, dress, tote, shirt]);
    expect(ids(await search({ q: word, sort: "newest" }))).toEqual([tote, coat, dress, shirt]);
  });

  it("sorts by relevance, with the viewer's taste breaking ties", async () => {
    expect(
      ids(await search({ q: `${word} linen` }))
        .slice(0, 2)
        .sort(),
    ).toEqual([shirt, dress].sort());
    expect(ids(await search({ q: `${word} linen shirt` }))[0]).toBe(shirt);

    await setTaste({ [tasteB]: 2, [tasteA]: 1 });
    expect(ids(await search({ q: "velvetine loafer" }))).toEqual([loaferB, loaferA]);
    await setTaste({ [tasteA]: 2, [tasteB]: 1 });
    expect(ids(await search({ q: "velvetine loafer" }))).toEqual([loaferA, loaferB]);
  });

  describe("brand limit", () => {
    const query = "brindlewick";
    const [loud, frame] = ["Quor'v\u00e4ne", "Thornframe"];
    const shop = "Lindenmoor Shop";
    const spread = Array.from({ length: 63 }, (_, i) => ({
      id: randomUUID() as string,
      brand: i < 40 ? loud : i === 62 ? frame : `Spread Brand ${i % 5}`,
      store: i >= 30 && i < 40 ? shop : "Search Test Supply",
    }));
    const brandOf = new Map(spread.map(({ id, brand }) => [id, brand]));
    const loudIn = (found: string[]) => found.filter((id) => brandOf.get(id) === loud).length;
    const everyId = spread.map(({ id }) => id).sort();

    async function pages(params: Record<string, string>, limit: number) {
      const found: string[] = [];
      let cursor: string | null = null;
      do {
        const page: Results = await search({
          ...params,
          limit: String(limit),
          ...(cursor ? { cursor } : {}),
        });
        expect(page.total).toBe(spread.length);
        found.push(...ids(page));
        cursor = page.nextCursor;
      } while (cursor);
      return found;
    }

    beforeAll(async () => {
      await db
        .insertInto("products")
        .values(
          spread.map(({ id, brand, store }, i) => ({
            id,
            source_id: sourceId,
            external_id: id,
            title:
              i < 30
                ? `${query} lindenmoor shop quorvane thornframe ${query} lindenmoor shop`
                : `${query} Long Wool Vest quorvane and thornframe by lindenmoor of a shop`,
            brand,
            store_name: store,
            url: "https://search.example/spread",
            price_cents: brand === loud ? 100 : 200,
            currency: "USD",
            colors: ["purple"],
            ...photo,
          })),
        )
        .execute();
    });

    it("shows every match exactly once at any page size", async () => {
      for (const q of [query, `${query} quorvane`, `${query} thornframe`, `${query} ${shop}`]) {
        const whole = await pages({ q }, 50);
        expect([...whole].sort()).toEqual(everyId);
        for (const limit of [3, 7, 10, 24]) expect(await pages({ q }, limit)).toEqual(whole);
      }
    });

    it("limits a brand by relevance only", async () => {
      const found = await pages({ q: query }, 50);
      for (let i = 0; i + 10 <= 30; i++) {
        expect(loudIn(found.slice(i, i + 10))).toBeLessThanOrEqual(3);
      }
      expect(await pages({ q: query, color: "purple,green" }, 24)).toEqual(found);
      expect(loudIn((await pages({ q: query, sort: "price_asc" }, 50)).slice(0, 40))).toBe(40);
    });

    it("exempts a named brand, whatever its punctuation and accents, and only that one", async () => {
      for (const name of ["quorvane", "Quor'v\u00e4ne", "quor vane"]) {
        const found = ids(await search({ q: `${query} ${name}`, limit: "20" }));
        expect(loudIn(found)).toBeGreaterThan(10);
      }
      const other = ids(await search({ q: `${query} thornframe`, limit: "20" }));
      expect(loudIn(other)).toBeLessThanOrEqual(6);
    });
  });

  it("pages with a cursor, and the count matches the total", async () => {
    for (const sort of ["relevance", "price_asc", "price_desc", "newest"]) {
      const seen: string[] = [];
      let cursor: string | null = null;
      let total = 0;
      do {
        const page: Results = await search({
          q: word,
          sort,
          limit: "3",
          ...(cursor ? { cursor } : {}),
        });
        seen.push(...ids(page));
        total = page.total;
        cursor = page.nextCursor;
      } while (cursor);
      expect(seen).toHaveLength(4);
      expect(new Set(seen).size).toBe(4);
      expect(total).toBe(await count({ q: word }));
    }
    const combos: Record<string, string>[] = [
      { q: word },
      { q: word, dept: "men" },
      { q: word, color: "black" },
      { q: word, color: "white,red", dept: "women" },
      { q: word, price: "50_100" },
      { q: word, dept: "women", price_max: "20000" },
      { q: "quilfeather", dept: "men,unisex", price_min: "1000" },
      { q: "nothingmatcheszz" },
    ];
    for (const params of combos) {
      expect((await search(params)).total).toBe(await count(params));
    }
    expect((await search({ q: word, cursor: "40" })).total).toBe(4);
  });

  const storedSearches = async (query: string) =>
    (
      await db
        .selectFrom("search_queries")
        .select("searches")
        .where("query", "=", query)
        .executeTakeFirst()
    )?.searches ?? 0;

  it("searches, counts and pages with the corrected words, and stores only those", async () => {
    const typo = "qiullfaether";
    const right = await search({ q: `${word} linen` });
    const found = await search({ q: `${typo} linen` });
    expect(found.total).toBe(2);
    expect(ids(found)).toEqual(ids(right));
    expect(await count({ q: `${typo} linen` })).toBe(2);
    expect(await count({ q: `${typo} linen`, dept: "women" })).toBe(1);

    const first = await search({ q: typo, limit: "3" });
    const second = await search({ q: typo, limit: "3", cursor: first.nextCursor ?? "" });
    expect([...ids(first), ...ids(second)]).toEqual(ids(await search({ q: word })));
    expect(second.nextCursor).toBeNull();

    const stored = await db
      .selectFrom("search_queries")
      .select("query")
      .where("query", "like", `%${typo}%`)
      .execute();
    expect(stored).toEqual([]);
    expect(await storedSearches(`${word} linen`)).toBe(1);
  });

  it("stores the right spelling of a typo that search tolerates by itself", async () => {
    expect((await search({ q: "velvetne loafer" }, others[0])).total).toBe(2);
    expect(await storedSearches("velvetne loafer")).toBe(0);
    expect(await storedSearches("velvetine loafer")).toBeGreaterThan(0);
  });

  it("leaves a query alone when its words match but not together, or nothing is close", async () => {
    expect((await search({ q: `${word} velvetine` })).total).toBe(0);
    expect((await search({ q: "asdfgh" })).total).toBe(0);
    expect(await count({ q: "asdfgh" })).toBe(0);
  });

  it("counts each person once a day per query, for plain first-page searches only", async () => {
    const q = `${word} coat`;
    for (let i = 0; i < 3; i += 1) await search({ q: `  ${q.toUpperCase()} ` });
    expect(await storedSearches(q)).toBe(1);

    await search({ q, dept: "unisex" }, others[0]);
    await search({ q, color: "red" }, others[0]);
    await search({ q, price: "200_plus" }, others[0]);
    await search({ q, price_min: "100" }, others[0]);
    await search({ q, sort: "newest" }, others[0]);
    await search({ q, cursor: "1" }, others[0]);
    expect(await storedSearches(q)).toBe(1);

    await search({ q }, others[0]);
    await search({ q }, others[1]);
    expect(await storedSearches(q)).toBe(3);
  });

  it("suggests visible styles and popular queries that still have results", async () => {
    const everyone = [bearer, ...others];
    const searchBy = async (q: string, people: number) => {
      for (const token of everyone.slice(0, people)) await search({ q }, token);
    };
    await searchBy(`  ${word.toUpperCase()}   Wool  `, 3);
    await searchBy(`${word} canvas`, 2);
    for (let i = 0; i < 5; i += 1) await search({ q: `${word} tote` });
    await searchBy("nothingmatcheszz", 3);
    await searchBy(`${word} linen dress`, 3);
    await db
      .insertInto("search_queries")
      .values([
        { query: `${word} vanished`, day: sql<Date>`date_trunc('day', now(), 'UTC')`, searches: 9 },
        { query: "gossamerish", day: sql<Date>`date_trunc('day', now(), 'UTC')`, searches: 9 },
        {
          query: `${word} old`,
          day: sql<Date>`date_trunc('day', now(), 'UTC') - interval '30 days'`,
          searches: 9,
        },
      ])
      .onConflict((oc) => oc.columns(["query", "day"]).doUpdateSet({ searches: 9 }))
      .execute();

    const res = await get("/v1/search/suggestions");
    expect(res.status).toBe(200);
    const body = (await res.json()) as {
      styles: { id: string; name: string }[];
      popular: string[];
    };
    expect(body.styles).toContainEqual({ id: styleLabel, name: "Gossamerish" });
    expect(body.styles.map((style) => style.id)).not.toContain(tasteA);
    expect(body.popular).toContain(`${word} wool`);
    expect(body.popular).toContain(`${word} linen dress`);
    expect(body.popular).not.toContain(`${word} canvas`);
    expect(body.popular).not.toContain(`${word} tote`);
    expect(body.popular).not.toContain("nothingmatcheszz");
    expect(body.popular).not.toContain(`${word} vanished`);
    expect(body.popular).not.toContain("gossamerish");
    expect(body.popular).not.toContain(`${word} old`);
    expect(await storedSearches(`${word} linen dress`)).toBe(3);
  });

  it("checks popular queries in small batches until 8 have results", async () => {
    const day = sql<Date>`date_trunc('day', now(), 'UTC')`;
    const fresh = ["shirt", "dress", "coat", "tote", "linen", "wool", "canvas", "marlow", "ostra"];
    await db
      .insertInto("search_queries")
      .values([
        ...Array.from({ length: 6 }, (_, i) => ({
          query: `${word} gone${i}`,
          day,
          searches: 500 - i,
        })),
        ...fresh.map((w, i) => ({ query: `${word} ${w}`, day, searches: 400 - i })),
      ])
      .onConflict((oc) =>
        oc
          .columns(["query", "day"])
          .doUpdateSet((eb) => ({ searches: eb.ref("excluded.searches") })),
      )
      .execute();
    const res = await get("/v1/search/suggestions");
    const body = (await res.json()) as { popular: string[] };
    expect(body.popular.slice(0, 8)).toEqual(fresh.slice(0, 8).map((w) => `${word} ${w}`));
    await db.deleteFrom("search_queries").where("query", "like", `${word} %`).execute();
  });

  it("doesn't store queries longer than 60 characters", async () => {
    const long = `${word} ${"linen ".repeat(10)}`.trim();
    await search({ q: long });
    const stored = await db
      .selectFrom("search_queries")
      .select("query")
      .where("query", "=", long.toLowerCase())
      .execute();
    expect(stored).toEqual([]);
  });

  it("limits searches and counts per user", async () => {
    const limited = testApp(db, mock, {}, { searchLimiter: new FixedWindowLimiter(2, 60_000) }).app;
    const call = (path: string) =>
      limited.request(path, { headers: { authorization: `Bearer ${bearer}` } });
    expect((await call(`/v1/search?q=${word}`)).status).toBe(200);
    expect((await call(`/v1/search/count?q=${word}`)).status).toBe(200);
    const blocked = await call(`/v1/search?q=${word}`);
    expect(blocked.status).toBe(429);
    expect(blocked.headers.get("retry-after")).toBeTruthy();
    expect((await call("/v1/search/suggestions")).status).toBe(200);
  });

  it("limits suggestions per user", async () => {
    const limited = testApp(
      db,
      mock,
      {},
      { suggestionsLimiter: new FixedWindowLimiter(1, 60_000) },
    ).app;
    const call = (token: string) =>
      limited.request("/v1/search/suggestions", { headers: { authorization: `Bearer ${token}` } });
    expect((await call(bearer)).status).toBe(200);
    const blocked = await call(bearer);
    expect(blocked.status).toBe(429);
    expect(blocked.headers.get("retry-after")).toBeTruthy();
    expect((await call(others[0] as string)).status).toBe(200);
    expect(
      (
        await limited.request(`/v1/search?q=${word}`, {
          headers: { authorization: `Bearer ${bearer}` },
        })
      ).status,
    ).toBe(200);
  });

  it("matches nothing for a query with no searchable words, and doesn't store it", async () => {
    for (const q of ["the", "!!!", "-", "a of the", "?!. ,"]) {
      const results = await search({ q });
      expect(results).toEqual({ products: [], total: 0, nextCursor: null });
      expect(await count({ q })).toBe(0);
      expect(await storedSearches(normalizeQuery(q))).toBe(0);
    }
    expect(ids(await search({ q: `the ${word} wool` }))).toEqual([coat]);
    expect(ids(await search({ q: `${word}!!` })).sort()).toEqual([shirt, dress, coat, tote].sort());
  });
});

describe("nextCursor", () => {
  it("points at the next page until the last one", () => {
    expect(nextCursor(0, 24, 100)).toBe("24");
    expect(nextCursor(72, 24, 100)).toBe("96");
    expect(nextCursor(96, 4, 100)).toBeNull();
    expect(nextCursor(200, 0, 100)).toBeNull();
  });

  it("stops before the deepest offset a cursor can hold", () => {
    expect(nextCursor(9975, 24, 20_000)).toBe("9999");
    expect(nextCursor(9976, 24, 20_000)).toBeNull();
    expect(nextCursor(9999, 24, 20_000)).toBeNull();
  });
});

describe("DailyKeySet", () => {
  it("counts a key once per UTC day and forgets everything when the day changes", () => {
    let now = Date.parse("2026-12-21T23:59:00Z");
    const set = new DailyKeySet(10, () => now);
    expect(set.add("ava linen")).toBe(true);
    expect(set.add("ava linen")).toBe(false);
    expect(set.add("ben linen")).toBe(true);
    now = Date.parse("2026-12-22T00:00:01Z");
    expect(set.add("ava linen")).toBe(true);
  });

  it("stops counting new keys once full, until the next day", () => {
    let now = Date.parse("2026-12-21T12:00:00Z");
    const set = new DailyKeySet(2, () => now);
    expect(set.add("a")).toBe(true);
    expect(set.add("b")).toBe(true);
    expect(set.add("c")).toBe(false);
    now += 86_400_000;
    expect(set.add("c")).toBe(true);
  });
});
