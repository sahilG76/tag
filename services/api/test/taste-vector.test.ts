import { randomUUID } from "node:crypto";
import { sql } from "kysely";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { tagEvent, topTaste } from "../src/taste.js";
import { mockProviders, type ProviderMock, testApp } from "./auth.js";
import { testDb } from "./db.js";

describe("tagEvent", () => {
  it.each([
    ["explore", 2, "board"],
    ["search", 0, "skip"],
    ["friend_board", 0, "friendBoard"],
    ["friend_board", 1, "friendBoard"],
  ] as const)("reads a Tag from %s on %i boards as %s", (source, boards, event) => {
    expect(tagEvent(source, boards)).toBe(event);
  });
});

describe("taste vector", () => {
  const db = testDb();
  const sourceId = randomUUID();
  const [minimal, western, coats] = [randomUUID(), randomUUID(), randomUUID()];
  const labelIds = [minimal, western, coats];
  const coat = randomUUID();
  const unbranded = randomUUID();
  const westernIds = Array.from({ length: 5 }, () => randomUUID());
  const email = `taste.${randomUUID()}@taste-vector.test`;
  let mock: ProviderMock;
  let app: ReturnType<typeof testApp>["app"];
  let token: string;
  let userId: string;

  const call = (method: string, path: string, body?: unknown) =>
    app.request(`/v1${path}`, {
      method,
      headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });

  const post = (productId: string, boardIds: string[] = [], source = "explore") =>
    call("POST", "/tags", { productId, boardIds, source });

  async function tag(productId: string, boardIds: string[] = [], source = "explore") {
    const res = await post(productId, boardIds, source);
    expect(res.status).toBe(201);
    return ((await res.json()) as { id: string }).id;
  }

  async function createBoard() {
    const res = await call("POST", "/boards", { name: "Taste" });
    return ((await res.json()) as { id: string }).id;
  }

  async function scores() {
    const rows = await db
      .selectFrom("user_taste")
      .select(["dim", "dim_id", "score"])
      .where("user_id", "=", userId)
      .execute();
    return Object.fromEntries(rows.map((row) => [`${row.dim}:${row.dim_id}`, row.score]));
  }

  async function expectCoatEvents(total: number) {
    const now = await scores();
    expect(Object.keys(now).sort()).toEqual(
      [`brand:acne studios`, `label:${coats}`, `label:${minimal}`].sort(),
    );
    expect(now[`label:${minimal}`]).toBeCloseTo(0.8 * total, 4);
    expect(now[`label:${coats}`]).toBeCloseTo(0.5 * total, 4);
    expect(now["brand:acne studios"]).toBeCloseTo(0.5 * total, 4);
  }

  async function seed(dim_id: string, score: number, daysAgo = 0) {
    await db
      .insertInto("user_taste")
      .values({
        user_id: userId,
        dim: "label",
        dim_id,
        score,
        updated_at: sql`now() - make_interval(hours => ${daysAgo * 24})`,
      })
      .execute();
  }

  async function clearUserData() {
    await db.deleteFrom("boards").where("owner_id", "=", userId).execute();
    await db.deleteFrom("tags").where("user_id", "=", userId).execute();
    await db.deleteFrom("hidden_products").where("user_id", "=", userId).execute();
    await db.deleteFrom("user_taste").where("user_id", "=", userId).execute();
  }

  beforeAll(async () => {
    mock = await mockProviders();
    ({ app } = testApp(db, mock));
    const res = await app.request("/api/auth/sign-in/social", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        provider: "google",
        idToken: { token: await mock.googleIdToken({ email }) },
      }),
    });
    token = res.headers.get("set-auth-token") ?? "";
    userId = (
      await db.selectFrom("user").select("id").where("email", "=", email).executeTakeFirstOrThrow()
    ).id;
    await db
      .insertInto("profiles")
      .values({ user_id: userId, username: `taste${userId.slice(-8)}`, name: "Taste" })
      .execute();
    await db
      .insertInto("sources")
      .values({ id: sourceId, kind: "shopify", name: "Taste Test", domain: `${sourceId}.example` })
      .execute();
    await db
      .insertInto("products")
      .values(
        [coat, unbranded, ...westernIds].map((id) => ({
          id,
          source_id: sourceId,
          external_id: id,
          title: "Taste product",
          brand: id === coat ? " Acne Studios " : id === unbranded ? " " : "ACNE STUDIOS",
          store_name: "Taste Test Store",
          url: `https://taste.example/${id}`,
          price_cents: 1000,
          currency: "USD",
        })),
      )
      .execute();
    await db
      .insertInto("labels")
      .values(
        labelIds.map((id) => ({
          id,
          slug: `taste-vector-${id}`,
          name: `Taste ${id}`,
          kind: id === coats ? ("category" as const) : ("style" as const),
          status: "visible" as const,
        })),
      )
      .execute();
    await db
      .insertInto("product_labels")
      .values([
        { product_id: coat, label_id: minimal, weight: 0.8, label_version: 1 },
        { product_id: coat, label_id: coats, weight: 0.5, label_version: 1 },
        { product_id: unbranded, label_id: minimal, weight: 1, label_version: 1 },
        ...westernIds.map((product_id) => ({
          product_id,
          label_id: western,
          weight: 0.9,
          label_version: 1,
        })),
      ])
      .execute();
  });

  beforeEach(clearUserData);

  afterAll(async () => {
    await clearUserData();
    await db.deleteFrom("profiles").where("user_id", "=", userId).execute();
    await db.deleteFrom("user").where("id", "=", userId).execute();
    await db.deleteFrom("product_labels").where("label_id", "in", labelIds).execute();
    await db.deleteFrom("labels").where("id", "in", labelIds).execute();
    await db.deleteFrom("products").where("source_id", "=", sourceId).execute();
    await db.deleteFrom("sources").where("id", "=", sourceId).execute();
    mock.restore();
    await db.destroy();
  });

  it("adds 1.0 for a Tag saved to a board, once however many boards", async () => {
    await tag(coat, [await createBoard(), await createBoard()]);
    await expectCoatEvents(1);
  });

  it("adds 0.6 for Skip", async () => {
    await tag(coat);
    await expectCoatEvents(0.6);
  });

  it("adds 0.8 for a Tag from a friend's board", async () => {
    await tag(coat, [await createBoard()], "friend_board");
    await expectCoatEvents(0.8);
  });

  it("takes 0.5 off for an untag, once when it is repeated", async () => {
    const id = await tag(coat, [await createBoard()]);
    const deletes = await Promise.all([
      call("DELETE", `/tags/${id}`),
      call("DELETE", `/tags/${id}`),
    ]);
    expect(deletes.map((res) => res.status).sort()).toEqual([204, 404]);
    await expectCoatEvents(0.5);
  });

  it("counts a repeated Tag once, one after another and at the same time", async () => {
    const concurrent = await Promise.all([post(coat), post(coat), post(coat)]);
    expect(concurrent.map((res) => res.status).sort()).toEqual([201, 409, 409]);
    expect((await post(coat, [await createBoard()])).status).toBe(409);
    await expectCoatEvents(0.6);
  });

  it("leaves taste alone when a Tag changes boards or a save is refused", async () => {
    const board = await createBoard();
    expect((await post(coat, [randomUUID()])).status).toBe(422);
    expect(await scores()).toEqual({});

    const id = await tag(coat);
    await call("PUT", `/tags/${id}/boards`, { boardIds: [board] });
    await call("DELETE", `/boards/${board}/items/${id}`);
    await call("POST", `/boards/${board}/items`, { tagIds: [id] });
    await expectCoatEvents(0.6);
  });

  describe("Suggest less like this", () => {
    const hide = async (id: string) =>
      expect((await call("PUT", `/explore/hidden/${id}`)).status).toBe(204);
    const undo = async (id: string) =>
      expect((await call("DELETE", `/explore/hidden/${id}`)).status).toBe(204);
    const hidden = async () =>
      (
        await db
          .selectFrom("hidden_products")
          .select("product_id")
          .where("user_id", "=", userId)
          .execute()
      ).map((row) => row.product_id);
    const age = async (days: number) => {
      const back = sql.lit(days * 24);
      await sql`update user_taste set updated_at = updated_at - make_interval(hours => ${back}) where user_id = ${userId}`.execute(
        db,
      );
      await sql`update hidden_products set created_at = created_at - make_interval(hours => ${back}) where user_id = ${userId}`.execute(
        db,
      );
    };

    it("lowers the styles and brand, and the category less, once when repeated", async () => {
      await Promise.all([hide(coat), hide(coat)]);
      await hide(coat);
      const now = await scores();
      expect(now[`label:${minimal}`]).toBeCloseTo(-0.6 * 0.8, 4);
      expect(now[`label:${coats}`]).toBeCloseTo(-0.15 * 0.5, 4);
      expect(now["brand:acne studios"]).toBeCloseTo(-0.4, 4);
      expect(await hidden()).toEqual([coat]);
    });

    it("adds up over products of one style", async () => {
      await Promise.all(westernIds.map(hide));
      const now = await scores();
      expect(now[`label:${western}`]).toBeCloseTo(5 * -0.6 * 0.9, 4);
      expect(now["brand:acne studios"]).toBeCloseTo(5 * -0.4, 4);
    });

    it("fades by half in 45 days", async () => {
      const [first, second] = westernIds as [string, string];
      await hide(first);
      await age(45);
      await hide(second);
      expect((await scores())[`label:${western}`]).toBeCloseTo(-0.6 * 0.9 * 1.5, 4);
    });

    it("keeps a picked category well above zero after one hide", async () => {
      await seed(coats, 1);
      await hide(coat);
      expect((await topTaste(db, userId, "label", 5)).map((entry) => entry.dimId)).toEqual([coats]);
      expect((await scores())[`label:${coats}`]).toBeGreaterThan(0.9);
    });

    it("gives back exactly what it took on Undo, once, also after other changes and time", async () => {
      await seed(minimal, 1);
      await undo(coat);
      expect(await scores()).toEqual({ [`label:${minimal}`]: 1 });

      await hide(coat);
      await tag(unbranded);
      await age(45);
      await Promise.all([undo(coat), undo(coat)]);

      const now = await scores();
      expect(now[`label:${minimal}`]).toBeCloseTo((1 + 0.6) / 2, 4);
      expect(now[`label:${coats}`]).toBeCloseTo(0, 4);
      expect(now["brand:acne studios"]).toBeCloseTo(0, 4);
      expect(await hidden()).toEqual([]);
    });

    it("is undone by tagging the product, and refused while it is tagged", async () => {
      await hide(coat);
      const id = await tag(coat);
      await expectCoatEvents(0.6);
      expect(await hidden()).toEqual([]);

      const refused = await call("PUT", `/explore/hidden/${coat}`);
      expect(refused.status).toBe(409);
      expect(await refused.json()).toEqual({ error: "already_tagged", tagId: id });
      await expectCoatEvents(0.6);
    });

    it("answers 404 for an unknown product and 401 without a session", async () => {
      const path = `/explore/hidden/${randomUUID()}`;
      expect((await call("PUT", path)).status).toBe(404);
      expect((await app.request(`/v1${path}`, { method: "PUT" })).status).toBe(401);
      expect((await app.request(`/v1${path}`, { method: "DELETE" })).status).toBe(401);
    });
  });

  it("moves labels only when the product has no brand", async () => {
    await tag(unbranded);
    expect(Object.keys(await scores())).toEqual([`label:${minimal}`]);
  });

  it("keeps every event when Tags are saved at the same time", async () => {
    const saves = await Promise.all([coat, ...westernIds].map((id) => post(id)));
    expect(saves.map((res) => res.status)).toEqual(saves.map(() => 201));
    const now = await scores();
    expect(now[`label:${western}`]).toBeCloseTo(5 * 0.6 * 0.9, 4);
    expect(now["brand:acne studios"]).toBeCloseTo(6 * 0.6 * 0.5, 4);
  });

  it("halves a score every 45 days when read, without rewriting it", async () => {
    await seed(minimal, 2, 45);
    await seed(western, 2, 90);
    const top = await topTaste(db, userId, "label", 5);
    expect(top.map((entry) => entry.dimId)).toEqual([minimal, western]);
    expect(top[0]?.score).toBeCloseTo(1, 4);
    expect(top[1]?.score).toBeCloseTo(0.5, 4);
    expect((await scores())[`label:${minimal}`]).toBe(2);
  });

  it("decays the stored score to now before adding an event", async () => {
    await seed(minimal, 2, 45);
    await tag(coat);
    const [entry] = await topTaste(db, userId, "label", 1);
    expect(entry?.dimId).toBe(minimal);
    expect(entry?.score).toBeCloseTo(1 + 0.6 * 0.8, 4);
  });

  it("shifts a seeded user's top labels after tagging in one style", async () => {
    await seed(minimal, 1);
    await seed(coats, 1);
    const before = await topTaste(db, userId, "label", 2);
    expect(before.map((entry) => entry.dimId).sort()).toEqual([minimal, coats].sort());

    for (const id of westernIds) await tag(id);

    const [first] = await topTaste(db, userId, "label", 2);
    expect(first?.dimId).toBe(western);
    expect(first?.score).toBeCloseTo(5 * 0.6 * 0.9, 4);
    expect((await topTaste(db, userId, "brand", 5)).map((entry) => entry.dimId)).toEqual([
      "acne studios",
    ]);
  });
});
