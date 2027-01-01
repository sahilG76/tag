import { randomUUID } from "node:crypto";
import { sql } from "kysely";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { findCandidates, loadViewer, rankFeed, scoreProducts } from "../src/explore.js";
import { FixedWindowLimiter } from "../src/rate-limit.js";
import { IMPRESSION_BATCH_LIMIT } from "../src/routes/explore.js";
import type { Timestamp } from "../src/schema.js";
import { mockProviders, type ProviderMock, testApp } from "./auth.js";
import { asApi, testDb } from "./db.js";

interface Page {
  requestId: string;
  products: { id: string; tagged: boolean; available: boolean; image: unknown }[];
  nextCursor: string | null;
}

describe("Explore", () => {
  const db = testDb();
  const sourceId = randomUUID();
  const [minimal, western, coats] = [randomUUID(), randomUUID(), randomUUID()];
  const labelIds = [minimal, western, coats];
  const products = Array.from({ length: 400 }, (_, i) => ({
    id: randomUUID(),
    style: i % 2 === 0 ? minimal : western,
    brand: `Explore Brand ${i % 25}`,
  }));
  const [noPhoto, soldOut, unlisted] = [randomUUID(), randomUUID(), randomUUID()] as [
    string,
    string,
    string,
  ];
  const emails: string[] = [];
  let mock: ProviderMock;
  let app: ReturnType<typeof testApp>["app"];
  let me: { id: string; token: string };
  let other: { id: string; token: string };

  async function signIn() {
    const email = `explore.${randomUUID()}@explore.test`;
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
      .values({ user_id: id, username: `explore${id.slice(-8)}`, name: "Explore" })
      .execute();
    return { id, token: res.headers.get("set-auth-token") ?? "" };
  }

  const call = (method: string, path: string, body?: unknown, as = me, on = app) =>
    on.request(`/v1${path}`, {
      method,
      headers: { authorization: `Bearer ${as.token}`, "content-type": "application/json" },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });

  async function explore(query = "") {
    const res = await call("GET", `/explore${query}`);
    expect(res.status).toBe(200);
    return (await res.json()) as Page;
  }

  async function wholeFeed() {
    const pages = [await explore("?limit=50")];
    for (let cursor = pages[0]?.nextCursor; cursor; cursor = pages.at(-1)?.nextCursor) {
      pages.push(await explore(`?limit=50&cursor=${cursor}`));
    }
    return pages.flatMap((page) => page.products.map((product) => product.id));
  }

  const ranking = async () => rankFeed(db, await loadViewer(db, me.id));

  const impressions = () =>
    db
      .selectFrom("impressions")
      .select(["product_id", "surface", "request_id", "rank", "features"])
      .where("user_id", "=", me.id)
      .orderBy("rank")
      .execute();

  const pickTaste = (labels: string[]) =>
    db
      .insertInto("user_taste")
      .values(labels.map((dim_id) => ({ user_id: me.id, dim: "label" as const, dim_id, score: 1 })))
      .execute();

  const styleOf = new Map<string, string>(products.map((product) => [product.id, product.style]));
  const own = (ids: string[]) => ids.filter((id) => styleOf.has(id));

  beforeAll(async () => {
    mock = await mockProviders();
    const exploreLimiter = new FixedWindowLimiter(1000, 60_000);
    ({ app } = testApp(db, mock, {}, { exploreLimiter }));
    me = await signIn();
    other = await signIn();
    await db
      .insertInto("sources")
      .values({ id: sourceId, kind: "shopify", name: "Explore", domain: `${sourceId}.example` })
      .execute();
    await db
      .insertInto("labels")
      .values(
        labelIds.map((id) => ({
          id,
          slug: `explore-${id}`,
          name: `Explore ${id}`,
          kind: id === coats ? ("category" as const) : ("style" as const),
          status: "visible" as const,
        })),
      )
      .execute();
    const base = {
      source_id: sourceId,
      title: "Explore product",
      store_name: "Explore Store",
      url: "https://explore.example/p",
      price_cents: 1000,
      currency: "USD",
      image_key: "products/explore",
      image_w: 1080,
      image_h: 1350,
      first_seen_at: sql<Timestamp>`now() - interval '60 days'`,
    };
    await db
      .insertInto("products")
      .values([
        ...products.map(({ id, style, brand }) => ({
          ...base,
          id,
          external_id: id,
          brand,
          label_ids: [style, coats],
        })),
        ...[noPhoto, soldOut, unlisted].map((id) => ({
          ...base,
          id,
          external_id: id,
          label_ids: [minimal, coats],
          image_key: id === noPhoto ? null : base.image_key,
          availability: id === soldOut ? ("unavailable" as const) : ("available" as const),
          listed: id !== unlisted,
        })),
      ])
      .execute();
    await db
      .insertInto("product_labels")
      .values(
        [
          ...products,
          ...[noPhoto, soldOut, unlisted].map((id) => ({ id, style: minimal })),
        ].flatMap(({ id, style }) => [
          { product_id: id, label_id: style, weight: 0.9, label_version: 1 },
          { product_id: id, label_id: coats, weight: 0.5, label_version: 1 },
        ]),
      )
      .execute();
  });

  beforeEach(async () => {
    for (const table of [
      "impressions",
      "feed_snapshots",
      "tags",
      "hidden_products",
      "user_taste",
    ] as const) {
      await db.deleteFrom(table).where("user_id", "=", me.id).execute();
    }
    await db
      .updateTable("profiles")
      .set({ browse_lean: null })
      .where("user_id", "=", me.id)
      .execute();
  });

  afterAll(async () => {
    await db.deleteFrom("user").where("email", "in", emails).execute();
    await db.deleteFrom("products").where("source_id", "=", sourceId).execute();
    await db.deleteFrom("labels").where("id", "in", labelIds).execute();
    await db.deleteFrom("sources").where("id", "=", sourceId).execute();
    mock.restore();
    await db.destroy();
  });

  it("gives a cold-start user a full feed from picks, and one with no picks too", async () => {
    const fillsFeed = async () => {
      expect(new Set(await ranking()).size).toBe(300);
      const feed = await wholeFeed();
      expect(new Set(feed).size).toBe(feed.length);
      const { product_ids } = await db
        .selectFrom("feed_snapshots")
        .select("product_ids")
        .where("user_id", "=", me.id)
        .orderBy("created_at", "desc")
        .limit(1)
        .executeTakeFirstOrThrow();
      expect(own(feed)).toEqual(own(product_ids));
    };
    await fillsFeed();
    await pickTaste([minimal, coats]);
    await fillsFeed();
  });

  it("gives the same order for the same data, and new exploration once a page is served", async () => {
    await pickTaste([minimal]);
    const [first, second] = await db
      .transaction()
      .setIsolationLevel("repeatable read")
      .execute(async (trx) => {
        const api = asApi(trx);
        const viewer = await loadViewer(api, me.id);
        return [await rankFeed(api, viewer), await rankFeed(api, await loadViewer(api, me.id))];
      });
    expect(second).toEqual(first);
    await explore();
    expect(await ranking()).not.toEqual(first);
  });

  it("shifts the next snapshot after five Tags in one style", async () => {
    await pickTaste([minimal, coats]);
    const westernShare = (ids: string[]) =>
      ids.slice(0, 24).filter((id) => styleOf.get(id) === western).length;
    const before = westernShare(await wholeFeed());

    const five = products.filter((product) => product.style === western).slice(0, 5);
    for (const { id } of five) {
      const res = await call("POST", "/tags", { productId: id, boardIds: [], source: "explore" });
      expect(res.status).toBe(201);
    }
    const after = await wholeFeed();
    expect(westernShare(after)).toBeGreaterThan(before + 5);
    expect(after).not.toEqual(expect.arrayContaining([five[0]?.id]));
  });

  it("never has products without a photo, sold out or unlisted", async () => {
    await pickTaste([minimal, coats]);
    const feed = await wholeFeed();
    for (const id of [noPhoto, soldOut, unlisted]) expect(feed).not.toContain(id);
  });

  it("skips products tagged or sold out after the ranking and still fills the page", async () => {
    await pickTaste([minimal]);
    const first = await explore("?limit=5");
    const { product_ids } = await db
      .selectFrom("feed_snapshots")
      .select("product_ids")
      .where("id", "=", first.requestId)
      .executeTakeFirstOrThrow();
    const [tagged, gone] = product_ids.slice(5, 7) as [string, string];
    await db
      .insertInto("tags")
      .values({ user_id: me.id, product_id: tagged, source: "explore" })
      .execute();
    await db
      .updateTable("products")
      .set({ availability: "unavailable" })
      .where("id", "=", gone)
      .execute();

    const second = await explore(`?limit=5&cursor=${first.nextCursor}`);
    await db
      .updateTable("products")
      .set({ availability: "available" })
      .where("id", "=", gone)
      .execute();

    expect(second.requestId).toBe(first.requestId);
    const expected = own(product_ids.slice(7, 12));
    const served = own(second.products.map((product) => product.id));
    expect(served.slice(0, expected.length)).toEqual(expected);
    expect(second.products.every((product) => product.available && !product.tagged)).toBe(true);
  });

  it("hides a product from an open feed and later ones, not from search, until Undo", async () => {
    await pickTaste([minimal]);
    const first = await explore("?limit=5");
    const shown = first.products.map((product) => product.id);
    const ahead = (await explore(`?limit=5&cursor=${first.nextCursor}`)).products[0]?.id as string;
    for (const id of [shown[0], ahead]) {
      expect((await call("PUT", `/explore/hidden/${id}`)).status).toBe(204);
    }

    const next = await explore(`?limit=5&cursor=${first.nextCursor}`);
    expect(next.products).toHaveLength(5);
    expect(next.products.map((product) => product.id)).not.toContain(ahead);
    const { matched, random } = await findCandidates(db, await loadViewer(db, me.id));
    expect([...matched, ...random]).not.toContain(ahead);
    const viewer = await loadViewer(db, other.id);
    const theirs = await findCandidates(db, viewer);
    expect([...theirs.matched, ...theirs.random]).toContain(ahead);
    const search = await call("GET", "/search?q=explore%20product&limit=1");
    const total = ((await search.json()) as { total: number }).total;

    expect((await call("DELETE", `/explore/hidden/${ahead}`)).status).toBe(204);
    const again = await call("GET", "/search?q=explore%20product&limit=1");
    expect(((await again.json()) as { total: number }).total).toBe(total);
    const restored = await explore(`?limit=5&cursor=${first.nextCursor}`);
    expect(restored.products[0]?.id).toBe(ahead);
  });

  it("shows less of a style after several hides, and still shows its category", async () => {
    await pickTaste([minimal, western, coats]);
    const westernShare = (ids: string[]) =>
      ids.slice(0, 48).filter((id) => styleOf.get(id) === western).length;
    const before = westernShare(await ranking());

    const four = products.filter((product) => product.style === western).slice(0, 4);
    for (const { id } of four) await call("PUT", `/explore/hidden/${id}`);

    const after = await ranking();
    expect(westernShare(after)).toBeLessThan(before / 2);
    expect(own(after.slice(0, 48)).length).toBeGreaterThan(40);
  });

  it("answers 410 for an expired cursor and for someone else's", async () => {
    const { nextCursor, requestId } = await explore();
    expect((await call("GET", `/explore?cursor=${nextCursor}`, undefined, other)).status).toBe(410);
    await db
      .updateTable("feed_snapshots")
      .set({ created_at: sql`now() - interval '31 minutes'` })
      .where("id", "=", requestId)
      .execute();
    expect((await call("GET", `/explore?cursor=${nextCursor}`)).status).toBe(410);
    expect((await call("GET", "/explore?cursor=nope")).status).toBe(400);

    await explore();
    const kept = await db
      .selectFrom("feed_snapshots")
      .select("id")
      .where("user_id", "=", me.id)
      .execute();
    expect(kept.map((row) => row.id)).not.toContain(requestId);
  });

  it("logs served cards once with rank and features, and counts them as seen", async () => {
    await pickTaste([minimal]);
    const page = await explore("?limit=3");
    await call("GET", `/explore?limit=3&cursor=${page.requestId}.0`);
    const rows = await impressions();
    expect(rows.map((row) => row.product_id)).toEqual(page.products.map((product) => product.id));
    expect(rows.map((row) => row.rank)).toEqual([1, 2, 3]);
    expect(rows[0]).toMatchObject({ surface: "explore", request_id: page.requestId });
    expect(rows[0]?.features).toMatchObject({ taste: expect.any(Number), seen: 0 });
    expect(rows[0]?.features).not.toHaveProperty("lean");

    const id = page.products[0]?.id as string;
    const scored = await scoreProducts(db, await loadViewer(db, me.id), [id]);
    expect(scored.get(id)?.features.seen).toBe(1);
  });

  it("logs viewed cards once, only from the viewer's own ranking", async () => {
    await pickTaste([minimal]);
    const page = await explore("?limit=3");
    const [a, b] = page.products.map((product) => product.id) as [string, string];
    const batch = { requestId: page.requestId, productIds: [a, a, b, noPhoto] };
    const sent = await Promise.all([
      call("POST", "/impressions", batch),
      call("POST", "/impressions", batch),
      call("POST", "/impressions", batch, other),
    ]);
    expect(sent.map((res) => res.status)).toEqual([204, 204, 204]);

    const viewed = (await impressions()).filter((row) => row.features === null);
    expect(viewed.map((row) => row.product_id)).toEqual([a, b]);
    const scored = await scoreProducts(db, await loadViewer(db, me.id), [a]);
    expect(scored.get(a)?.features.seen).toBe(1);
  });

  it("applies the brand's taste", async () => {
    const id = products[0]?.id as string;
    await db
      .insertInto("user_taste")
      .values({ user_id: me.id, dim: "brand", dim_id: "explore brand 0", score: 2 })
      .execute();
    const features = (await scoreProducts(db, await loadViewer(db, me.id), [id])).get(id)?.features;
    expect(features?.brand).toBeCloseTo(2, 4);
  });

  it("moves seen products down when nothing matches taste", async () => {
    const page = await explore("?limit=24");
    const seen = page.products.map((product) => product.id);
    const fillers = (await ranking()).filter((id, index) => index % 8 !== 7 && styleOf.has(id));
    expect(fillers.slice(0, 60).filter((id) => seen.includes(id))).toEqual([]);
  });

  describe("with a browse choice", () => {
    const kinds = {
      men: ["men"],
      women: ["women"],
      unisex: ["unisex"],
      none: [],
      menAndWomen: ["men", "women"],
      womenAndUnisex: ["women", "unisex"],
    };
    type Kind = keyof typeof kinds;
    const kindNames = Object.keys(kinds) as Kind[];
    const kindOf = new Map(
      products.map(({ id }, i) => [id as string, kindNames[Math.floor(i / 2) % 6] as Kind]),
    );
    const kindsIn = (ids: string[]) =>
      new Set(ids.flatMap((id) => (kindOf.has(id) ? [kindOf.get(id) as Kind] : [])));

    const choose = (browse_lean: string[] | null) =>
      db.updateTable("profiles").set({ browse_lean }).where("user_id", "=", me.id).execute();
    const setDepartments = (departmentOf: (kind: Kind) => string[]) =>
      Promise.all(
        kindNames.map((kind) =>
          db
            .updateTable("products")
            .set({ department: departmentOf(kind) })
            .where(
              "id",
              "in",
              [...kindOf].filter(([, of]) => of === kind).map(([id]) => id),
            )
            .execute(),
        ),
      );

    beforeAll(() => setDepartments((kind) => kinds[kind]));
    afterAll(() => setDepartments(() => []));

    const forMen: Kind[] = ["men", "unisex", "none", "menAndWomen", "womenAndUnisex"];
    const forWomen: Kind[] = ["women", "unisex", "none", "menAndWomen", "womenAndUnisex"];
    const table: [string, string[] | null, Kind[]][] = [
      ["Menswear", ["men"], forMen],
      ["Womenswear", ["women"], forWomen],
      ["Unisex", ["unisex"], ["unisex", "none", "womenAndUnisex"]],
      ["Menswear and Unisex", ["men", "unisex"], forMen],
      ["Menswear and Womenswear", ["men", "women"], kindNames],
      ["Everything", null, kindNames],
    ];

    it.each(table)(
      "%s shows only what it covers, in every part of the feed",
      async (_, lean, shown) => {
        await choose(lean);
        const room = Math.min(
          300,
          [...kindOf.values()].filter((kind) => shown.includes(kind)).length,
        );

        const untrained = await findCandidates(db, await loadViewer(db, me.id));
        expect(kindsIn(untrained.random)).toEqual(new Set(shown));

        await pickTaste([minimal]);
        await db
          .insertInto("user_taste")
          .values({ user_id: me.id, dim: "brand", dim_id: "explore brand 1", score: 2 })
          .execute();
        const { matched, random } = await findCandidates(db, await loadViewer(db, me.id));
        expect(kindsIn(matched)).toEqual(new Set(shown));
        expect(kindsIn(random)).toEqual(new Set(shown));

        const feed = await wholeFeed();
        expect(kindsIn(feed)).toEqual(new Set(shown));
        expect(feed.length).toBeGreaterThanOrEqual(room);
      },
    );

    it("does not fade as the viewer tags", async () => {
      await choose(["men"]);
      await db
        .insertInto("tags")
        .values(
          products
            .slice(0, 60)
            .map(({ id }) => ({ user_id: me.id, product_id: id, source: "explore" as const })),
        )
        .execute();
      expect(kindsIn(await wholeFeed())).toEqual(new Set(forMen));
    });

    it("applies a changed choice to a ranking made before it", async () => {
      const first = await explore("?limit=5");
      await choose(["women"]);
      const second = await explore(`?limit=50&cursor=${first.nextCursor}`);
      expect(second.products).toHaveLength(50);
      expect(kindsIn(second.products.map((product) => product.id))).toEqual(new Set(forWomen));
    });
  });

  it("gives a large and a small brand similar room among the candidates", async () => {
    await pickTaste([minimal]);
    const [large, small] = [`Large ${randomUUID()}`, `Small ${randomUUID()}`];
    const sized = [
      ...Array.from({ length: 300 }, () => ({ id: randomUUID(), brand: large })),
      ...Array.from({ length: 12 }, () => ({ id: randomUUID(), brand: small })),
    ];
    const inBrand = (brand: string, ids: string[]) =>
      sized.filter((product) => product.brand === brand && ids.includes(product.id)).length;
    const add = (labels: string[]) =>
      db
        .insertInto("products")
        .values(
          sized.map(({ id, brand }) => ({
            id,
            source_id: sourceId,
            external_id: id,
            title: "Explore product",
            brand,
            store_name: "Explore Store",
            url: "https://explore.example/p",
            currency: "USD",
            image_key: "products/explore",
            image_w: 1080,
            image_h: 1350,
            label_ids: labels,
            first_seen_at: sql<Timestamp>`now() - interval '60 days'`,
          })),
        )
        .execute();
    const candidates = async () => findCandidates(db, await loadViewer(db, me.id));

    await add([]);
    const { matched: before, random } = await candidates();
    const firstOfEach = random.slice(0, 100);
    expect(random.length).toBeLessThanOrEqual(1000 - before.length);
    const turns = random.filter((id) => sized.some((product) => product.id === id));
    expect(inBrand(large, turns.slice(24))).toBe(turns.length - 24);
    expect(Math.abs(inBrand(large, firstOfEach) - inBrand(small, firstOfEach))).toBeLessThanOrEqual(
      1,
    );

    await db
      .insertInto("product_labels")
      .values(
        sized.map(({ id }) => ({
          product_id: id,
          label_id: minimal,
          weight: 1,
          label_version: 1,
        })),
      )
      .execute();
    await db
      .updateTable("products")
      .set({ label_ids: [minimal] })
      .where("brand", "in", [large, small])
      .execute();
    const { matched } = await candidates();
    await db.deleteFrom("products").where("brand", "in", [large, small]).execute();
    expect(inBrand(large, matched)).toBe(80);
    expect(inBrand(small, matched)).toBe(12);
  });

  it("fills the feed when only one brand is left to show", async () => {
    const one = Array.from({ length: 320 }, () => randomUUID() as string);
    await db
      .insertInto("products")
      .values(
        one.map((id) => ({
          id,
          source_id: sourceId,
          external_id: id,
          title: "Explore product",
          brand: "Only Brand",
          store_name: "Explore Store",
          url: "https://explore.example/p",
          currency: "USD",
          image_key: "products/explore",
          image_w: 1080,
          image_h: 1350,
        })),
      )
      .execute();
    const feed = await db
      .transaction()
      .execute(async (trx) => {
        await trx
          .updateTable("products")
          .set({ listed: false })
          .where("brand", "is distinct from", "Only Brand")
          .where("source_id", "=", sourceId)
          .execute();
        await sql`insert into tags (user_id, product_id, source) select ${me.id}, id, 'explore' from products where listed and brand is distinct from 'Only Brand'`.execute(
          trx,
        );
        const ranked = await rankFeed(asApi(trx), await loadViewer(asApi(trx), me.id));
        throw Object.assign(new Error("rollback"), { ranked });
      })
      .catch((error: { ranked?: string[] }) => error.ranked);
    await db.deleteFrom("products").where("id", "in", one).execute();
    expect(new Set(feed).size).toBe(300);
    expect(feed?.filter((id) => !one.includes(id)).length).toBeLessThan(10);
  });

  it("caps the batch, limits the rate and needs a session", async () => {
    const productIds = Array.from({ length: IMPRESSION_BATCH_LIMIT + 1 }, () => randomUUID());
    const batch = { requestId: randomUUID(), productIds };
    expect((await call("POST", "/impressions", batch)).status).toBe(400);

    const limited = testApp(
      db,
      mock,
      {},
      {
        exploreLimiter: new FixedWindowLimiter(1, 60_000),
        impressionsLimiter: new FixedWindowLimiter(1, 60_000),
      },
    ).app;
    const small = { ...batch, productIds: [randomUUID()] };
    expect((await call("GET", "/explore", undefined, me, limited)).status).toBe(200);
    expect((await call("GET", "/explore", undefined, me, limited)).status).toBe(429);
    expect((await call("POST", "/impressions", small, me, limited)).status).toBe(204);
    const refused = await call("POST", "/impressions", small, me, limited);
    expect(refused.status).toBe(429);
    expect(refused.headers.get("retry-after")).toMatch(/^\d+$/);

    expect((await app.request("/v1/explore")).status).toBe(401);
    expect((await app.request("/v1/impressions", { method: "POST" })).status).toBe(401);
  });
});
