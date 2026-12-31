import { randomUUID } from "node:crypto";
import { sql } from "kysely";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { BOARD_TAG_LIMIT } from "../src/board-items.js";
import { mockProviders, type ProviderMock, testApp } from "./auth.js";
import { testDb } from "./db.js";

const sourceId = randomUUID();
const productIds = Array.from({ length: 7 }, () => randomUUID());
const [coat, mug, scarf, boots, lamp, spare, gone] = productIds as [
  string,
  string,
  string,
  string,
  string,
  string,
  string,
];
const styleId = randomUUID();

interface Account {
  id: string;
  token: string;
}

describe("Tags and boards", () => {
  const db = testDb();
  let mock: ProviderMock;
  let app: ReturnType<typeof testApp>["app"];
  const emails: string[] = [];
  let me: Account;
  let friend: Account;
  let stranger: Account;

  async function signIn(label: string): Promise<Account> {
    const email = `${label}.${randomUUID()}@tags.test`;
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
    await db
      .insertInto("profiles")
      .values({
        user_id: user.id,
        username: `${label}${user.id.replace(/-/g, "").slice(-8)}`,
        name: label,
      })
      .execute();
    return { id: user.id, token };
  }

  function call(account: Account, method: string, path: string, body?: unknown) {
    const authorization = `Bearer ${account.token}`;
    if (body === undefined)
      return app.request(`/v1${path}`, { method, headers: { authorization } });
    return app.request(`/v1${path}`, {
      method,
      headers: { authorization, "content-type": "application/json" },
      body: JSON.stringify(body),
    });
  }

  async function json<T = Record<string, unknown>>(res: Response | Promise<Response>) {
    return (await (await res).json()) as T;
  }

  async function createBoard(account: Account, name: string): Promise<string> {
    const res = await call(account, "POST", "/boards", { name });
    expect(res.status).toBe(201);
    return (await json<{ id: string }>(res)).id;
  }

  async function tag(account: Account, productId: string, boardIds: string[] = []) {
    const res = await call(account, "POST", "/tags", { productId, boardIds, source: "explore" });
    expect(res.status).toBe(201);
    return (await json<{ id: string }>(res)).id;
  }

  async function boardItems(account: Account, boardId: string) {
    const page = await json<{ items: { tagId: string }[] }>(
      call(account, "GET", `/boards/${boardId}`),
    );
    return page.items.map((item) => item.tagId);
  }

  async function boardRow(boardId: string) {
    return db
      .selectFrom("boards")
      .select((eb) => [
        eb.ref("updated_at").$castTo<Date>().as("updated_at"),
        eb.ref("shared_at").$castTo<Date | null>().as("shared_at"),
      ])
      .where("id", "=", boardId)
      .executeTakeFirstOrThrow();
  }

  async function backdate(boardId: string) {
    await db
      .updateTable("boards")
      .set({ updated_at: sql`'2026-01-01T00:00:00Z'::timestamptz` })
      .where("id", "=", boardId)
      .execute();
  }

  async function befriend(a: Account, b: Account) {
    const [user_a, user_b] = [a.id, b.id].sort() as [string, string];
    await db.insertInto("friendships").values({ user_a, user_b }).execute();
  }

  async function unfriend(a: Account, b: Account) {
    const [user_a, user_b] = [a.id, b.id].sort() as [string, string];
    await db
      .deleteFrom("friendships")
      .where("user_a", "=", user_a)
      .where("user_b", "=", user_b)
      .execute();
  }

  async function clearUserData() {
    const ids = [me, friend, stranger].map((account) => account.id);
    await db.deleteFrom("boards").where("owner_id", "in", ids).execute();
    await db.deleteFrom("tags").where("user_id", "in", ids).execute();
    await db
      .deleteFrom("friendships")
      .where((eb) => eb.or([eb("user_a", "in", ids), eb("user_b", "in", ids)]))
      .execute();
  }

  beforeAll(async () => {
    mock = await mockProviders();
    ({ app } = testApp(db, mock, {}, { devRoutes: true }));
    await db
      .insertInto("sources")
      .values({ id: sourceId, kind: "shopify", name: "Tags Test", domain: `${sourceId}.example` })
      .execute();
    await db
      .insertInto("products")
      .values(
        productIds.map((id, i) => ({
          id,
          source_id: sourceId,
          external_id: `tags-${i}`,
          title: `Product ${i}`,
          store_name: "Tags Test Store",
          url: `https://tags.example/${i}`,
          price_cents: 1000 + i,
          currency: "USD",
          availability: id === gone ? "unavailable" : "available",
          image_key: `products/${i}/1080.webp`,
          image_w: 1080,
          image_h: 1350,
        })),
      )
      .execute();
    await db
      .insertInto("labels")
      .values({
        id: styleId,
        slug: `tags-test-${styleId.slice(-6)}`,
        name: "Minimal",
        kind: "style",
        definition: "Clean lines.",
        status: "visible",
      })
      .execute();
    await db
      .insertInto("product_labels")
      .values({ product_id: coat, label_id: styleId, weight: 0.8, label_version: 1 })
      .execute();
    me = await signIn("me");
    friend = await signIn("friend");
    stranger = await signIn("stranger");
  });

  beforeEach(clearUserData);

  afterAll(async () => {
    await clearUserData();
    await db
      .deleteFrom("profiles")
      .where("user_id", "in", [me.id, friend.id, stranger.id])
      .execute();
    await db.deleteFrom("user").where("email", "in", emails).execute();
    await db.deleteFrom("product_labels").where("label_id", "=", styleId).execute();
    await db.deleteFrom("labels").where("id", "=", styleId).execute();
    await db.deleteFrom("products").where("source_id", "=", sourceId).execute();
    await db.deleteFrom("sources").where("id", "=", sourceId).execute();
    mock.restore();
    await db.destroy();
  });

  describe("save sheet", () => {
    it("saves to the picked boards, at the end of each, with the price at save", async () => {
      const linen = await createBoard(me, "Summer linen");
      const trip = await createBoard(me, "Spring trip");
      const first = await tag(me, mug, [linen]);
      await backdate(linen);

      const res = await call(me, "POST", "/tags", {
        productId: coat,
        boardIds: [linen, trip],
        source: "friend_board",
        sourceRef: trip,
      });
      expect(res.status).toBe(201);
      const saved = await json<Record<string, unknown> & { id: string }>(res);
      expect(saved).toMatchObject({
        product: { id: coat, tagged: true, priceCents: 1000 },
        source: "friend_board",
        priceCentsAtSave: 1000,
      });
      expect(saved.boards).toEqual(
        expect.arrayContaining([
          { id: linen, name: "Summer linen" },
          { id: trip, name: "Spring trip" },
        ]),
      );
      expect(await boardItems(me, linen)).toEqual([first, saved.id]);
      expect(await boardItems(me, trip)).toEqual([saved.id]);
      expect((await boardRow(linen)).updated_at.toISOString()).not.toBe("2026-01-01T00:00:00.000Z");
    });

    it("creates a new private board from + New board and saves to it", async () => {
      const res = await call(me, "POST", "/boards", { name: "  Spring trip  " });
      expect(res.status).toBe(201);
      const board = await json<{ id: string }>(res);
      expect(board).toMatchObject({ name: "Spring trip", visibility: "private", tagCount: 0 });

      await tag(me, coat, [board.id]);
      const page = await json<{ board: { tagCount: number; cover: unknown[] } }>(
        call(me, "GET", `/boards/${board.id}`),
      );
      expect(page.board.tagCount).toBe(1);
      expect(page.board.cover).toEqual([
        { key: "products/0/1080.webp", width: 1080, height: 1350, blurhash: null },
      ]);
    });

    it("creates a board friends can see, shared once it has a Tag", async () => {
      const res = await call(me, "POST", "/boards", { name: "Spring trip", visibility: "friends" });
      expect(res.status).toBe(201);
      const board = await json<{ id: string }>(res);
      expect(board).toMatchObject({ name: "Spring trip", visibility: "friends", tagCount: 0 });
      expect((await boardRow(board.id)).shared_at).toBeNull();

      await tag(me, coat, [board.id]);
      expect((await boardRow(board.id)).shared_at).not.toBeNull();
    });

    it("refuses a board with an unknown visibility", async () => {
      const res = await call(me, "POST", "/boards", { name: "Spring trip", visibility: "public" });
      expect(res.status).toBe(400);
    });

    it("Skip saves to Tags only", async () => {
      const id = await tag(me, coat, []);
      const page = await json<{ tags: { id: string; boards: unknown[] }[] }>(
        call(me, "GET", "/me/tags"),
      );
      expect(page.tags).toEqual([expect.objectContaining({ id, boards: [] })]);
    });

    it("answers already_tagged with the existing Tag for a second save of a product", async () => {
      const id = await tag(me, coat);
      const res = await call(me, "POST", "/tags", {
        productId: coat,
        boardIds: [],
        source: "search",
      });
      expect(res.status).toBe(409);
      expect(await res.json()).toEqual({ error: "already_tagged", tagId: id });
    });

    it("saves nothing when a picked board isn't the viewer's", async () => {
      const theirs = await createBoard(friend, "Theirs");
      const res = await call(me, "POST", "/tags", {
        productId: coat,
        boardIds: [theirs],
        source: "explore",
      });
      expect(res.status).toBe(422);
      expect(await res.json()).toEqual({ error: "unknown_board" });
      expect(await db.selectFrom("tags").where("user_id", "=", me.id).execute()).toEqual([]);
    });

    it("refuses unavailable and unknown products", async () => {
      const unavailable = await call(me, "POST", "/tags", {
        productId: gone,
        boardIds: [],
        source: "explore",
      });
      expect(unavailable.status).toBe(422);
      expect(await unavailable.json()).toEqual({ error: "product_unavailable" });
      const unknown = await call(me, "POST", "/tags", {
        productId: randomUUID(),
        boardIds: [],
        source: "explore",
      });
      expect(await unknown.json()).toEqual({ error: "unknown_product" });
    });

    it("changes a Tag's boards, keeping it in Tags when none are left", async () => {
      const linen = await createBoard(me, "Summer linen");
      const trip = await createBoard(me, "Spring trip");
      const id = await tag(me, coat, [linen]);
      await backdate(linen);

      const moved = await call(me, "PUT", `/tags/${id}/boards`, { boardIds: [trip] });
      expect(moved.status).toBe(200);
      expect((await json<{ boards: unknown[] }>(moved)).boards).toEqual([
        { id: trip, name: "Spring trip" },
      ]);
      expect(await boardItems(me, linen)).toEqual([]);
      expect(await boardItems(me, trip)).toEqual([id]);
      expect((await boardRow(linen)).updated_at.toISOString()).not.toBe("2026-01-01T00:00:00.000Z");

      const none = await call(me, "PUT", `/tags/${id}/boards`, { boardIds: [] });
      expect((await json<{ boards: unknown[] }>(none)).boards).toEqual([]);
      const page = await json<{ tags: { id: string }[] }>(call(me, "GET", "/me/tags"));
      expect(page.tags.map((t) => t.id)).toEqual([id]);
    });

    it("keeps others from changing or removing a Tag", async () => {
      const id = await tag(me, coat);
      expect((await call(friend, "PUT", `/tags/${id}/boards`, { boardIds: [] })).status).toBe(404);
      expect((await call(friend, "DELETE", `/tags/${id}`)).status).toBe(404);
    });

    it("removes a Tag from Tags and from every board, moving their updated_at", async () => {
      const linen = await createBoard(me, "Summer linen");
      const id = await tag(me, coat, [linen]);
      await backdate(linen);

      expect((await call(me, "DELETE", `/tags/${id}`)).status).toBe(204);
      expect(await boardItems(me, linen)).toEqual([]);
      expect((await boardRow(linen)).updated_at.toISOString()).not.toBe("2026-01-01T00:00:00.000Z");
      expect((await json<{ tags: unknown[] }>(call(me, "GET", "/me/tags"))).tags).toEqual([]);
      expect((await call(me, "DELETE", `/tags/${id}`)).status).toBe(404);
    });
  });

  describe("GET /v1/me/tags", () => {
    it("lists only the viewer's Tags, newest first, in pages", async () => {
      const ids = [];
      for (const productId of [coat, mug, scarf]) ids.push(await tag(me, productId));
      await tag(friend, boots);

      const first = await json<{ tags: { id: string }[]; nextCursor: string | null }>(
        call(me, "GET", "/me/tags?limit=2"),
      );
      expect(first.tags.map((t) => t.id)).toEqual([ids[2], ids[1]]);
      expect(first.nextCursor).not.toBeNull();
      const second = await json<{ tags: { id: string }[]; nextCursor: string | null }>(
        call(me, "GET", `/me/tags?limit=2&cursor=${first.nextCursor}`),
      );
      expect(second).toEqual({ tags: [expect.objectContaining({ id: ids[0] })], nextCursor: null });
    });
  });

  describe("product cards", () => {
    it("carry tagged for the viewer, and Tag detail shows the style label once tagged", async () => {
      const before = await json(call(me, "GET", `/products/${coat}`));
      expect(before).toMatchObject({ tagged: false, styleLabel: null });

      await tag(me, coat);
      const after = await json(call(me, "GET", `/products/${coat}`));
      expect(after).toMatchObject({ tagged: true, styleLabel: { id: styleId, name: "Minimal" } });
      const forFriend = await json(call(friend, "GET", `/products/${coat}`));
      expect(forFriend).toMatchObject({ tagged: false, styleLabel: null });

      const list = await json<{ products: { id: string; tagged: boolean }[] }>(
        call(me, "GET", "/dev/products"),
      );
      expect(list.products.find((p) => p.id === coat)?.tagged).toBe(true);
      expect(list.products.find((p) => p.id === mug)?.tagged).toBe(false);
    });

    it("stay untagged without a session", async () => {
      const res = await app.request(`/v1/products/${coat}`);
      expect(res.status).toBe(200);
      expect(await res.json()).toMatchObject({ tagged: false, styleLabel: null });
    });
  });

  describe("boards", () => {
    it("lists boards by Recent or Custom and moves them in Custom", async () => {
      const a = await createBoard(me, "A");
      const b = await createBoard(me, "B");
      const c = await createBoard(me, "C");
      await createBoard(friend, "Not mine");
      const order = async (sort: string) =>
        (
          await json<{ boards: { id: string }[] }>(call(me, "GET", `/me/boards?sort=${sort}`))
        ).boards.map((board) => board.id);

      expect(await order("custom")).toEqual([c, b, a]);
      await backdate(c);
      await backdate(b);
      await tag(me, coat, [a]);
      expect((await order("recent"))[0]).toBe(a);

      expect((await call(me, "PUT", `/boards/${c}/position`, { after: a })).status).toBe(204);
      expect(await order("custom")).toEqual([b, a, c]);
      expect((await call(me, "PUT", `/boards/${a}/position`, { after: null })).status).toBe(204);
      expect(await order("custom")).toEqual([a, b, c]);
      expect((await call(me, "PUT", `/boards/${b}/position`, { after: c })).status).toBe(204);
      expect(await order("custom")).toEqual([a, c, b]);
      expect((await call(me, "PUT", `/boards/${b}/position`, {})).status).toBe(204);
      expect(await order("custom")).toEqual([b, a, c]);

      expect((await call(me, "PUT", `/boards/${a}/position`, { after: a })).status).toBe(422);
      expect((await call(friend, "PUT", `/boards/${a}/position`, { after: null })).status).toBe(
        404,
      );
    });

    it("renames a board and switches its visibility", async () => {
      const id = await createBoard(me, "Old name");
      const res = await call(me, "PATCH", `/boards/${id}`, {
        name: "New name",
        visibility: "friends",
      });
      expect(res.status).toBe(200);
      expect(await res.json()).toMatchObject({ id, name: "New name", visibility: "friends" });
      expect((await call(friend, "PATCH", `/boards/${id}`, { name: "Mine now" })).status).toBe(404);
      expect((await call(me, "PATCH", `/boards/${id}`, { name: "   " })).status).toBe(400);
    });

    it("marks a board shared the first time it is friends-visible with a Tag", async () => {
      const empty = await createBoard(me, "Empty");
      await call(me, "PATCH", `/boards/${empty}`, { visibility: "friends" });
      expect((await boardRow(empty)).shared_at).toBeNull();
      await tag(me, coat, [empty]);
      const sharedAt = (await boardRow(empty)).shared_at;
      expect(sharedAt).not.toBeNull();

      await call(me, "PATCH", `/boards/${empty}`, { visibility: "private" });
      await call(me, "PATCH", `/boards/${empty}`, { visibility: "friends" });
      expect((await boardRow(empty)).shared_at).toEqual(sharedAt);

      const full = await createBoard(me, "Full");
      await tag(me, mug, [full]);
      expect((await boardRow(full)).shared_at).toBeNull();
      await call(me, "PATCH", `/boards/${full}`, { visibility: "friends" });
      expect((await boardRow(full)).shared_at).not.toBeNull();
    });

    it("deletes a board and keeps its Tags", async () => {
      const id = await createBoard(me, "Doomed");
      const other = await createBoard(me, "Other");
      const tagId = await tag(me, coat, [id, other]);
      expect((await call(friend, "DELETE", `/boards/${id}`)).status).toBe(404);

      expect((await call(me, "DELETE", `/boards/${id}`)).status).toBe(204);
      const page = await json<{ tags: { id: string; boards: unknown[] }[] }>(
        call(me, "GET", "/me/tags"),
      );
      expect(page.tags).toEqual([
        expect.objectContaining({ id: tagId, boards: [{ id: other, name: "Other" }] }),
      ]);
      expect((await call(me, "GET", `/boards/${id}`)).status).toBe(404);
    });
  });

  describe("board items", () => {
    it("adds Tags at the end, skips ones already there, and refuses others' Tags", async () => {
      const id = await createBoard(me, "Picks");
      const [t1, t2, t3] = [await tag(me, coat, [id]), await tag(me, mug), await tag(me, scarf)];
      const res = await call(me, "POST", `/boards/${id}/items`, { tagIds: [t3, t1, t2] });
      expect(await res.json()).toEqual({ added: 2 });
      expect(await boardItems(me, id)).toEqual([t1, t3, t2]);

      const theirs = await tag(friend, boots);
      const refused = await call(me, "POST", `/boards/${id}/items`, { tagIds: [theirs] });
      expect(refused.status).toBe(422);
      expect(await refused.json()).toEqual({ error: "unknown_tag" });
      expect((await call(friend, "POST", `/boards/${id}/items`, { tagIds: [theirs] })).status).toBe(
        404,
      );
    });

    it("removes a Tag from a board and keeps it in Tags", async () => {
      const id = await createBoard(me, "Picks");
      const t1 = await tag(me, coat, [id]);
      await backdate(id);
      expect((await call(friend, "DELETE", `/boards/${id}/items/${t1}`)).status).toBe(404);
      expect((await call(me, "DELETE", `/boards/${id}/items/${t1}`)).status).toBe(204);
      expect(await boardItems(me, id)).toEqual([]);
      expect((await boardRow(id)).updated_at.toISOString()).not.toBe("2026-01-01T00:00:00.000Z");
      expect((await json<{ tags: unknown[] }>(call(me, "GET", "/me/tags"))).tags).toHaveLength(1);
      expect((await call(me, "DELETE", `/boards/${id}/items/${t1}`)).status).toBe(404);
    });

    it("reorders Tags, keeping order across many moves", async () => {
      const id = await createBoard(me, "Order");
      const tags = [];
      for (const productId of [coat, mug, scarf, boots, lamp])
        tags.push(await tag(me, productId, [id]));
      const expected = [...tags];
      const move = async (tagId: string, after: string | null) => {
        expect(
          (await call(me, "PUT", `/boards/${id}/items/${tagId}/position`, { after })).status,
        ).toBe(204);
        expected.splice(expected.indexOf(tagId), 1);
        expected.splice(after === null ? 0 : expected.indexOf(after) + 1, 0, tagId);
        expect(await boardItems(me, id)).toEqual(expected);
      };

      for (let round = 0; round < 15; round++) {
        const [a, b] = [expected[4] as string, expected[0] as string];
        await move(a, b);
        await move(expected[2] as string, null);
      }
      await move(expected[0] as string, expected[4] as string);

      const last = expected.pop() as string;
      expect((await call(me, "PUT", `/boards/${id}/items/${last}/position`, {})).status).toBe(204);
      expected.unshift(last);
      expect(await boardItems(me, id)).toEqual(expected);

      const [x, y] = expected as [string, string];
      expect(
        (await call(me, "PUT", `/boards/${id}/items/${x}/position`, { after: x })).status,
      ).toBe(422);
      const loose = await tag(me, spare);
      expect(
        (await call(me, "PUT", `/boards/${id}/items/${x}/position`, { after: loose })).status,
      ).toBe(422);
      expect(
        (await call(me, "PUT", `/boards/${id}/items/${loose}/position`, { after: y })).status,
      ).toBe(404);
      expect(
        (await call(friend, "PUT", `/boards/${id}/items/${x}/position`, { after: null })).status,
      ).toBe(404);
    });

    it("pages a board's Tags in board order", async () => {
      const id = await createBoard(me, "Pages");
      const tags = [];
      for (const productId of [coat, mug, scarf]) tags.push(await tag(me, productId, [id]));
      const first = await json<{ items: { tagId: string }[]; nextCursor: string }>(
        call(me, "GET", `/boards/${id}?limit=2`),
      );
      expect(first.items.map((item) => item.tagId)).toEqual(tags.slice(0, 2));
      const second = await json<{ items: { tagId: string }[]; nextCursor: string | null }>(
        call(me, "GET", `/boards/${id}?limit=2&cursor=${first.nextCursor}`),
      );
      expect(second.items.map((item) => item.tagId)).toEqual(tags.slice(2));
      expect(second.nextCursor).toBeNull();
      expect((await call(me, "GET", `/boards/${id}?cursor=nonsense`)).status).toBe(400);
    });
  });

  describe(`the ${BOARD_TAG_LIMIT}-Tag limit`, () => {
    const fillerSource = randomUUID();
    const fillers = Array.from({ length: BOARD_TAG_LIMIT }, () => randomUUID());

    beforeAll(async () => {
      await db
        .insertInto("sources")
        .values({
          id: fillerSource,
          kind: "shopify",
          name: "Filler",
          domain: `${fillerSource}.example`,
        })
        .execute();
      await db
        .insertInto("products")
        .values(
          fillers.map((id, i) => ({
            id,
            source_id: fillerSource,
            external_id: `filler-${i}`,
            title: `Filler ${i}`,
            store_name: "Filler",
            url: `https://filler.example/${i}`,
            currency: "USD",
          })),
        )
        .execute();
    });

    afterAll(async () => {
      await clearUserData();
      await db.deleteFrom("products").where("source_id", "=", fillerSource).execute();
      await db.deleteFrom("sources").where("id", "=", fillerSource).execute();
    });

    async function fullBoard() {
      const id = await createBoard(me, "Full");
      const tags = await db
        .insertInto("tags")
        .values(
          fillers.map((product_id) => ({ user_id: me.id, product_id, source: "explore" as const })),
        )
        .returning("id")
        .execute();
      const res = await call(me, "POST", `/boards/${id}/items`, { tagIds: tags.map((t) => t.id) });
      expect(await res.json()).toEqual({ added: BOARD_TAG_LIMIT });
      return id;
    }

    it("refuses a Tag past the limit from the save sheet, saving nothing", async () => {
      const id = await fullBoard();
      const res = await call(me, "POST", "/tags", {
        productId: coat,
        boardIds: [id],
        source: "explore",
      });
      expect(res.status).toBe(422);
      expect(await res.json()).toEqual({ error: "board_full", boardId: id });
      expect(
        await db
          .selectFrom("tags")
          .where("user_id", "=", me.id)
          .where("product_id", "=", coat)
          .execute(),
      ).toEqual([]);

      const loose = await tag(me, coat);
      const moved = await call(me, "PUT", `/tags/${loose}/boards`, { boardIds: [id] });
      expect(moved.status).toBe(422);
    });

    it("refuses Tags past the limit from Add Tags", async () => {
      const id = await fullBoard();
      const extra = await tag(me, coat);
      const res = await call(me, "POST", `/boards/${id}/items`, { tagIds: [extra] });
      expect(res.status).toBe(422);
      expect(await res.json()).toEqual({ error: "board_full" });
    });
  });

  describe("concurrent writes", () => {
    const pause = () => new Promise((resolve) => setTimeout(resolve, 200));

    async function lockBoardAndAdd(
      boardId: string,
      tagId: string,
      during: () => Response | Promise<Response>,
    ) {
      let pending: Response | Promise<Response> | undefined;
      await db.transaction().execute(async (trx) => {
        await trx.selectFrom("boards").select("id").where("id", "=", boardId).forUpdate().execute();
        pending = during();
        await pause();
        await trx
          .insertInto("board_items")
          .values({ board_id: boardId, tag_id: tagId, position: "zz" })
          .execute();
      });
      return pending as Response | Promise<Response>;
    }

    it("changes a Tag's boards while another request adds it to one of them", async () => {
      const target = await createBoard(me, "Target");
      const id = await tag(me, coat);

      const res = await lockBoardAndAdd(target, id, () =>
        call(me, "PUT", `/tags/${id}/boards`, { boardIds: [target] }),
      );
      expect(res.status).toBe(200);
      expect(await boardItems(me, target)).toEqual([id]);
    });

    it("touches every board a removed Tag was on, including one it joined mid-request", async () => {
      const home = await createBoard(me, "Home");
      const joined = await createBoard(me, "Joined");
      const id = await tag(me, coat, [home]);
      await backdate(joined);

      let pending: Response | Promise<Response> | undefined;
      await db.transaction().execute(async (trx) => {
        await trx.selectFrom("boards").select("id").where("id", "=", joined).forUpdate().execute();
        await trx
          .insertInto("board_items")
          .values({ board_id: joined, tag_id: id, position: "zz" })
          .execute();
        pending = call(me, "DELETE", `/tags/${id}`);
        await pause();
      });
      expect((await (pending as Response | Promise<Response>)).status).toBe(204);
      expect((await boardRow(joined)).updated_at.toISOString()).not.toBe(
        "2026-01-01T00:00:00.000Z",
      );
      expect(await boardItems(me, joined)).toEqual([]);
    });

    it("gives boards created or moved at the same time distinct Custom positions", async () => {
      const created = await Promise.all(
        Array.from({ length: 6 }, (_, i) => createBoard(me, `Board ${i}`)),
      );
      const positions = async () =>
        (
          await db.selectFrom("boards").select("position").where("owner_id", "=", me.id).execute()
        ).map((board) => board.position);
      expect(new Set(await positions()).size).toBe(created.length);

      const [anchor, ...moving] = created as [string, ...string[]];
      const moves = await Promise.all(
        moving.map((id) => call(me, "PUT", `/boards/${id}/position`, { after: anchor })),
      );
      expect(moves.map((res) => res.status)).toEqual(moving.map(() => 204));
      expect(new Set(await positions()).size).toBe(created.length);
    });
  });

  describe("visibility", () => {
    it("shows a friends-visible board to friends only, with tagged for the viewer", async () => {
      const shared = await createBoard(me, "Shared");
      const secret = await createBoard(me, "Secret");
      await tag(me, coat, [shared, secret]);
      await tag(me, mug, [shared]);
      await call(me, "PATCH", `/boards/${shared}`, { visibility: "friends" });
      await befriend(me, friend);
      await tag(friend, mug);

      const res = await call(friend, "GET", `/boards/${shared}`);
      expect(res.status).toBe(200);
      const page = await json<{
        board: { owner: { userId: string } };
        items: { product: { id: string; tagged: boolean } }[];
      }>(res);
      expect(page.board.owner.userId).toBe(me.id);
      expect(page.items.map((item) => [item.product.id, item.product.tagged])).toEqual([
        [coat, false],
        [mug, true],
      ]);

      expect((await call(friend, "GET", `/boards/${secret}`)).status).toBe(404);
      expect((await call(stranger, "GET", `/boards/${shared}`)).status).toBe(404);
      expect((await json<{ boards: unknown[] }>(call(friend, "GET", "/me/boards"))).boards).toEqual(
        [],
      );

      await unfriend(me, friend);
      expect((await call(friend, "GET", `/boards/${shared}`)).status).toBe(404);
    });

    it("needs a session for every route", async () => {
      for (const [method, path] of [
        ["POST", "/v1/tags"],
        ["GET", "/v1/me/tags"],
        ["GET", "/v1/me/boards"],
        ["POST", "/v1/boards"],
        ["GET", `/v1/boards/${randomUUID()}`],
      ] as const) {
        expect((await app.request(path, { method })).status).toBe(401);
      }
    });
  });
});
