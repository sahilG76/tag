import { Hono } from "hono";
import { sql } from "kysely";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { rankingConfig } from "../src/ranking-config.js";
import { tasteRoutes } from "../src/routes/taste.js";
import { decayedScore, recordTasteEvent } from "../src/taste.js";
import { mockProviders, type ProviderMock, testApp } from "./auth.js";
import { asApi, testDb } from "./db.js";

const labelId = (n: number) => `01900000-0000-7000-8000-00000033${String(n).padStart(4, "0")}`;
const s1 = labelId(1);
const s2 = labelId(2);
const s3 = labelId(3);
const s4 = labelId(4);
const s5 = labelId(5);
const s6 = labelId(6);
const [c1, c2] = [labelId(11), labelId(12)];
const styleIds = [s1, s2, s3, s4, s5, s6];
const categoryIds = [c1, c2];
const hiddenId = labelId(21);
const offListId = labelId(22);
const unknownId = labelId(99);
const allLabelIds = [...styleIds, ...categoryIds, hiddenId, offListId];
const firstPosition = 33_001;
const { seedScore: SEED_SCORE, halfLifeDays, eventWeights } = rankingConfig.taste;

describe("taste routes", () => {
  const db = testDb();
  let mock: ProviderMock;
  let app: ReturnType<typeof testApp>["app"];
  let auth: ReturnType<typeof testApp>["auth"];
  const emails: string[] = [];
  let bearer: string;
  let userId: string;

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

  const putTaste = (body: unknown, token = bearer) =>
    app.request("/v1/me/taste", {
      method: "PUT",
      headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
      body: JSON.stringify(body),
    });

  const getTaste = (token = bearer) =>
    app.request("/v1/me/taste", { headers: { authorization: `Bearer ${token}` } });

  const picksFor = async (id: string) =>
    (
      await db
        .selectFrom("taste_picks")
        .select("label_id")
        .where("user_id", "=", id)
        .orderBy("label_id")
        .execute()
    ).map((row) => row.label_id);

  const tasteFor = (id: string) =>
    db
      .selectFrom("user_taste")
      .select(["dim", "dim_id", "score"])
      .where("user_id", "=", id)
      .orderBy("dim_id")
      .execute();

  const leanFor = async (id: string) =>
    (
      await db
        .selectFrom("profiles")
        .select("browse_lean")
        .where("user_id", "=", id)
        .executeTakeFirstOrThrow()
    ).browse_lean;

  beforeAll(async () => {
    mock = await mockProviders();
    ({ app, auth } = testApp(db, mock));
    const label = (id: string, kind: "style" | "category", status: "visible" | "hidden") => ({
      id,
      slug: `taste-test-${id.slice(-4)}`,
      name: `Taste Test ${id.slice(-4)}`,
      kind,
      status,
    });
    await db
      .insertInto("labels")
      .values([
        ...styleIds.map((id) => label(id, "style", "visible")),
        ...categoryIds.map((id) => label(id, "category", "visible")),
        label(hiddenId, "style", "hidden"),
        label(offListId, "style", "visible"),
      ])
      .execute();
    await db
      .insertInto("onboarding_labels")
      .values(
        [c1, ...styleIds, hiddenId, c2].map((label_id, index) => ({
          position: firstPosition + index,
          label_id,
        })),
      )
      .execute();

    ({ token: bearer, id: userId } = await signIn("taste.picker@gmail.com"));
    await db
      .insertInto("profiles")
      .values({ user_id: userId, username: "taste_picker", name: "Taste Picker" })
      .execute();
  });

  beforeEach(async () => {
    await db.deleteFrom("taste_picks").where("user_id", "=", userId).execute();
    await db.deleteFrom("user_taste").where("user_id", "=", userId).execute();
    await db
      .updateTable("profiles")
      .set({ browse_lean: null })
      .where("user_id", "=", userId)
      .execute();
  });

  afterAll(async () => {
    await db.deleteFrom("user").where("email", "in", emails).execute();
    await db.deleteFrom("onboarding_labels").where("label_id", "in", allLabelIds).execute();
    await db.deleteFrom("labels").where("id", "in", allLabelIds).execute();
    mock.restore();
    await db.destroy();
  });

  describe("GET /v1/onboarding/labels", () => {
    it("lists the onboarding list's visible labels in position order", async () => {
      const res = await app.request("/v1/onboarding/labels", {
        headers: { authorization: `Bearer ${bearer}` },
      });

      expect(res.status).toBe(200);
      const { labels } = (await res.json()) as { labels: { id: string; kind: string }[] };
      const ours = labels.filter((label) => allLabelIds.includes(label.id));
      expect(ours.map((label) => label.id)).toEqual([c1, ...styleIds, c2]);
      expect(ours[0]).toEqual({
        id: c1,
        slug: `taste-test-${c1.slice(-4)}`,
        name: `Taste Test ${c1.slice(-4)}`,
        kind: "category",
      });
    });

    it("needs a session", async () => {
      const res = await app.request("/v1/onboarding/labels");

      expect(res.status).toBe(401);
      expect(await res.json()).toEqual({ error: "unauthorized" });
    });
  });

  describe("GET /v1/me/taste", () => {
    it("returns the picks in the onboarding list's order, and the lean", async () => {
      await putTaste({ labelIds: [c2, s4, s3, s2, s1], browseLean: ["women", "unisex"] });

      const res = await getTaste();

      expect(res.status).toBe(200);
      expect(await res.json()).toEqual({
        labelIds: [s1, s2, s3, s4, c2],
        browseLean: ["women", "unisex"],
      });
    });

    it("leaves out picks that can no longer be saved", async () => {
      await db
        .insertInto("taste_picks")
        .values([s1, hiddenId, offListId].map((label_id) => ({ user_id: userId, label_id })))
        .execute();

      const res = await getTaste();

      expect(await res.json()).toEqual({ labelIds: [s1], browseLean: null });
    });

    it("is empty for someone who hasn't picked or made a profile", async () => {
      const other = await signIn("taste.unpicked@gmail.com");

      const res = await getTaste(other.token);

      expect(res.status).toBe(200);
      expect(await res.json()).toEqual({ labelIds: [], browseLean: null });
    });

    it("needs a session", async () => {
      const res = await app.request("/v1/me/taste");

      expect(res.status).toBe(401);
    });
  });

  describe("PUT /v1/me/taste", () => {
    const fivePicks = [...styleIds.slice(0, 4), c1];

    it("saves the picks, seeds each at the seed score and clears the lean when none is sent", async () => {
      await db
        .updateTable("profiles")
        .set({ browse_lean: ["men"] })
        .where("user_id", "=", userId)
        .execute();

      const res = await putTaste({ labelIds: fivePicks });

      expect(res.status).toBe(204);
      expect(await picksFor(userId)).toEqual([...fivePicks].sort());
      expect(await tasteFor(userId)).toEqual(
        [...fivePicks].sort().map((dim_id) => ({ dim: "label", dim_id, score: SEED_SCORE })),
      );
      expect(await leanFor(userId)).toBeNull();
    });

    it("stores a browse lean, without duplicates", async () => {
      const res = await putTaste({ labelIds: fivePicks, browseLean: ["women", "unisex", "women"] });

      expect(res.status).toBe(204);
      expect(await leanFor(userId)).toEqual(["unisex", "women"]);
    });

    it("treats a null lean as no lean", async () => {
      const res = await putTaste({ labelIds: fivePicks, browseLean: null });

      expect(res.status).toBe(204);
      expect(await leanFor(userId)).toBeNull();
    });

    it("ends the viewer's rankings when the browse choice changes, and only then", async () => {
      const rankings = async () =>
        (
          await db
            .selectFrom("feed_snapshots")
            .select("user_id")
            .where("user_id", "=", userId)
            .execute()
        ).length;
      await putTaste({ labelIds: fivePicks, browseLean: ["men", "unisex"] });
      await db.insertInto("feed_snapshots").values({ user_id: userId, product_ids: [] }).execute();

      await putTaste({ labelIds: fivePicks, browseLean: ["unisex", "men"] });
      expect(await rankings()).toBe(1);

      await putTaste({ labelIds: fivePicks, browseLean: null });
      expect(await rankings()).toBe(0);
    });

    it("replaces earlier picks and keeps scores already in the taste vector", async () => {
      await putTaste({ labelIds: fivePicks });
      await db
        .updateTable("user_taste")
        .set({ score: 2.5 })
        .where("user_id", "=", userId)
        .where("dim_id", "=", s1)
        .execute();

      const next = [s1, s5, s6, c1, c2];
      const res = await putTaste({ labelIds: next });

      expect(res.status).toBe(204);
      expect(await picksFor(userId)).toEqual([...next].sort());
      const scores = Object.fromEntries(
        (await tasteFor(userId)).map((row) => [row.dim_id, row.score]),
      );
      expect(scores[s1]).toBe(2.5);
      expect(scores[s5]).toBe(SEED_SCORE);
      expect(scores[c2]).toBe(SEED_SCORE);
    });

    it("takes the seed off dropped picks, keeping their rows, and puts it back when re-picked", async () => {
      await putTaste({ labelIds: fivePicks });
      await db
        .updateTable("user_taste")
        .set({ score: 2.5 })
        .where("user_id", "=", userId)
        .where("dim_id", "=", s2)
        .execute();

      await putTaste({ labelIds: [s1, s4, s5, s6, c1] });
      const afterDrop = Object.fromEntries(
        (await tasteFor(userId)).map((row) => [row.dim_id, row.score]),
      );
      expect(afterDrop[s2]).toBe(2.5 - SEED_SCORE);
      expect(afterDrop[s3]).toBe(0);
      expect(afterDrop[s1]).toBe(SEED_SCORE);
      expect(afterDrop[s5]).toBe(SEED_SCORE);

      await putTaste({ labelIds: fivePicks });
      const afterRepick = Object.fromEntries(
        (await tasteFor(userId)).map((row) => [row.dim_id, row.score]),
      );
      expect(afterRepick[s2]).toBe(2.5);
      expect(afterRepick[s3]).toBe(SEED_SCORE);
      expect(afterRepick[s5]).toBe(0);
    });

    describe("after time has passed", () => {
      const productId = "01900000-0000-7000-8000-000000330100";
      const sourceId = "01900000-0000-7000-8000-000000330200";
      const withoutS2 = [s1, s3, s4, s5, c1];

      const passHalfLife = async () => {
        const passed = sql`make_interval(hours => ${halfLifeDays * 24})`;
        await sql`update taste_picks set created_at = created_at - ${passed} where user_id = ${userId}`.execute(
          db,
        );
        await sql`update user_taste set updated_at = updated_at - ${passed} where user_id = ${userId}`.execute(
          db,
        );
      };

      const scoreNow = async (id: string) =>
        (
          await db
            .selectFrom("user_taste")
            .select(decayedScore().as("score"))
            .where("user_id", "=", userId)
            .where("dim_id", "=", id)
            .executeTakeFirstOrThrow()
        ).score;

      const tagS2 = () =>
        db.transaction().execute((trx) => recordTasteEvent(asApi(trx), userId, productId, "board"));

      beforeAll(async () => {
        await db
          .insertInto("sources")
          .values({ id: sourceId, kind: "shopify", name: "Taste Test", domain: "taste.example" })
          .execute();
        await db
          .insertInto("products")
          .values({
            id: productId,
            source_id: sourceId,
            external_id: "taste-1",
            title: "Taste Test Product",
            store_name: "Taste Test Store",
            url: "https://taste.example/1",
            price_cents: 1000,
            currency: "USD",
          })
          .execute();
        await db
          .insertInto("product_labels")
          .values({ product_id: productId, label_id: s2, weight: 1, label_version: 1 })
          .execute();
      });

      afterAll(async () => {
        await db.deleteFrom("products").where("id", "=", productId).execute();
        await db.deleteFrom("sources").where("id", "=", sourceId).execute();
      });

      it("adds a full seed as of now on top of what an old score has faded to", async () => {
        await db
          .insertInto("user_taste")
          .values({ user_id: userId, dim: "label", dim_id: s2, score: 2 })
          .execute();
        await passHalfLife();

        await putTaste({ labelIds: fivePicks });

        expect(await scoreNow(s2)).toBeCloseTo(1 + SEED_SCORE, 4);
      });

      it("leaves nothing of a dropped pick that was never tagged", async () => {
        await putTaste({ labelIds: fivePicks });
        await passHalfLife();

        await putTaste({ labelIds: withoutS2 });

        expect(await scoreNow(s2)).toBe(0);
      });

      it("keeps all that tagging earned when the pick is dropped", async () => {
        await putTaste({ labelIds: fivePicks });
        await passHalfLife();
        await tagS2();

        await putTaste({ labelIds: withoutS2 });

        expect(await scoreNow(s2)).toBeCloseTo(eventWeights.board, 4);
      });

      it("lets what tagging earned fade on its own schedule when the pick is dropped later", async () => {
        await putTaste({ labelIds: fivePicks });
        await passHalfLife();
        await tagS2();
        await passHalfLife();

        await putTaste({ labelIds: withoutS2 });

        expect(await scoreNow(s2)).toBeCloseTo(eventWeights.board / 2, 4);
      });

      it("counts a re-picked label's age from when it was picked again", async () => {
        await putTaste({ labelIds: fivePicks });
        await passHalfLife();
        await putTaste({ labelIds: withoutS2 });
        await putTaste({ labelIds: fivePicks });
        expect(await scoreNow(s2)).toBeCloseTo(SEED_SCORE, 4);

        await putTaste({ labelIds: withoutS2 });

        expect(await scoreNow(s2)).toBeCloseTo(0, 4);
      });

      it("doesn't touch a pick that is kept", async () => {
        await putTaste({ labelIds: fivePicks });
        await passHalfLife();

        await putTaste({ labelIds: withoutS2 });

        expect(await scoreNow(s1)).toBeCloseTo(SEED_SCORE / 2, 4);
      });
    });

    it.each([
      ["fewer than the minimum picks", fivePicks.slice(1), "too_few_picks"],
      ["the minimum only by repeating a pick", [...fivePicks.slice(1), s2], "too_few_picks"],
      ["only styles", styleIds.slice(0, 5), "no_category_picked"],
      ["a hidden label", [...fivePicks, hiddenId], "unknown_label"],
      ["a label off the onboarding list", [...fivePicks, offListId], "unknown_label"],
      ["an unknown label", [...fivePicks, unknownId], "unknown_label"],
    ])("refuses %s and saves nothing", async (_, labelIds, error) => {
      const res = await putTaste({ labelIds });

      expect(res.status).toBe(422);
      expect(await res.json()).toEqual({ error });
      expect(await picksFor(userId)).toEqual([]);
      expect(await tasteFor(userId)).toEqual([]);
    });

    it("refuses picks with no style", async () => {
      const extraCategories = [labelId(13), labelId(14), labelId(15)];
      await db
        .insertInto("labels")
        .values(
          extraCategories.map((id) => ({
            id,
            slug: `taste-test-${id.slice(-4)}`,
            name: `Taste Test ${id.slice(-4)}`,
            kind: "category" as const,
            status: "visible" as const,
          })),
        )
        .execute();
      await db
        .insertInto("onboarding_labels")
        .values(
          extraCategories.map((label_id, i) => ({ position: firstPosition + 100 + i, label_id })),
        )
        .execute();
      try {
        const res = await putTaste({ labelIds: [...categoryIds, ...extraCategories] });

        expect(res.status).toBe(422);
        expect(await res.json()).toEqual({ error: "no_style_picked" });
      } finally {
        await db.deleteFrom("onboarding_labels").where("label_id", "in", extraCategories).execute();
        await db.deleteFrom("labels").where("id", "in", extraCategories).execute();
      }
    });

    it("refuses a lean that isn't a department", async () => {
      const res = await putTaste({ labelIds: fivePicks, browseLean: ["kids"] });

      expect(res.status).toBe(400);
      expect(await res.json()).toMatchObject({ error: "invalid_request" });
    });

    it("refuses a user without a profile and saves nothing", async () => {
      const other = await signIn("taste.noprofile@gmail.com");

      const res = await putTaste({ labelIds: fivePicks }, other.token);

      expect(res.status).toBe(409);
      expect(await res.json()).toEqual({ error: "profile_required" });
      expect(await picksFor(other.id)).toEqual([]);
      expect(await tasteFor(other.id)).toEqual([]);
    });

    it("needs a session even when mounted without the other /me routes", async () => {
      const alone = new Hono().route("/v1", tasteRoutes({ db, auth }));

      const res = await alone.request("/v1/me/taste", {
        method: "PUT",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ labelIds: fivePicks }),
      });

      expect(res.status).toBe(401);
      expect(await res.json()).toEqual({ error: "unauthorized" });
    });

    it("needs a session", async () => {
      const res = await app.request("/v1/me/taste", {
        method: "PUT",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ labelIds: fivePicks }),
      });

      expect(res.status).toBe(401);
    });
  });
});
