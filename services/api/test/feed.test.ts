import { randomUUID } from "node:crypto";
import { sql } from "kysely";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { sharedBoardCaption } from "../src/feed.js";
import { mockProviders, type ProviderMock, testApp } from "./auth.js";
import { testDb } from "./db.js";

interface Account {
  id: string;
  token: string;
}

interface FeedCard {
  id: string;
  kind: "friend" | "shared_board";
  friend: { id: string; username: string; name: string; pronouns: string | null };
  board: { id: string; name: string } | null;
  caption: string | null;
  items: {
    tagId: string;
    product: Record<string, unknown> & { id: string; tagged: boolean };
    board: { id: string; name: string };
  }[];
  activityAt: string;
  unread: boolean;
}

interface FeedPage {
  cards: FeedCard[];
  hasFriends: boolean;
  asOf: string;
  nextCursor: string | null;
}

const sourceId = randomUUID();
const products = Array.from({ length: 6 }, () => randomUUID());
const [coat, mug, scarf, boots, lamp, vase] = products as [
  string,
  string,
  string,
  string,
  string,
  string,
];
const styleId = randomUUID();

describe("Friends feed", () => {
  const db = testDb();
  let mock: ProviderMock;
  let app: ReturnType<typeof testApp>["app"];
  const emails: string[] = [];
  let me: Account;
  let mark: Account;
  let maya: Account;
  let stranger: Account;

  async function signIn(name: string, pronouns: string | null): Promise<Account> {
    const email = `${randomUUID()}@feed.test`;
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
      .values({ user_id: id, username: `fd${id.replace(/-/g, "").slice(-12)}`, name, pronouns })
      .execute();
    return { id, token: res.headers.get("set-auth-token") ?? "" };
  }

  function call(account: Account, method: string, path: string, body?: unknown) {
    return app.request(`/v1${path}`, {
      method,
      headers: { authorization: `Bearer ${account.token}`, "content-type": "application/json" },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
  }

  async function feed(account: Account = me, query = ""): Promise<FeedPage> {
    const res = await call(account, "GET", `/feed${query}`);
    expect(res.status).toBe(200);
    return (await res.json()) as FeedPage;
  }

  const seen = async (asOf: string) =>
    expect((await call(me, "POST", "/feed/seen", { asOf })).status).toBe(204);

  async function board(owner: Account, name: string, visibility: "private" | "friends") {
    const res = await call(owner, "POST", "/boards", { name });
    const { id } = (await res.json()) as { id: string };
    if (visibility === "friends") await setVisibility(owner, id, "friends");
    return id;
  }

  const setVisibility = async (owner: Account, id: string, visibility: "private" | "friends") =>
    expect((await call(owner, "PATCH", `/boards/${id}`, { visibility })).status).toBe(200);

  async function tag(owner: Account, productId: string, boardIds: string[]) {
    const res = await call(owner, "POST", "/tags", { productId, boardIds, source: "explore" });
    expect(res.status).toBe(201);
    return ((await res.json()) as { id: string }).id;
  }

  const addToBoard = async (owner: Account, boardId: string, tagId: string) =>
    expect(
      (await call(owner, "POST", `/boards/${boardId}/items`, { tagIds: [tagId] })).status,
    ).toBe(200);

  const placedAt = (boardId: string, tagId: string, at: string) =>
    db
      .updateTable("board_items")
      .set({ added_at: sql`${at}::timestamptz` })
      .where("board_id", "=", boardId)
      .where("tag_id", "=", tagId)
      .execute();

  const sharedAt = (boardId: string, at: string) =>
    db.updateTable("boards").set({ shared_at: at }).where("id", "=", boardId).execute();

  const lastSeen = (at: string | null) =>
    db.updateTable("profiles").set({ feed_seen_at: at }).where("user_id", "=", me.id).execute();

  async function settle() {
    const ids = [mark.id, maya.id];
    await db
      .updateTable("boards")
      .set({ shared_at: sql`shared_at - interval '1 minute'` })
      .where("owner_id", "in", ids)
      .execute();
    await db
      .updateTable("board_items")
      .set({ added_at: sql`added_at - interval '1 minute'` })
      .where("board_id", "in", db.selectFrom("boards").select("id").where("owner_id", "in", ids))
      .execute();
  }

  async function slowTag(owner: Account, productId: string, boardId: string) {
    const trx = await db.startTransaction().execute();
    const { id } = await trx
      .insertInto("tags")
      .values({ user_id: owner.id, product_id: productId, source: "explore" })
      .returning("id")
      .executeTakeFirstOrThrow();
    await trx
      .insertInto("board_items")
      .values({ board_id: boardId, tag_id: id, position: "z0" })
      .execute();
    return { commit: () => trx.commit().execute() };
  }

  async function befriend(a: Account, b: Account) {
    const [user_a, user_b] = [a.id, b.id].sort() as [string, string];
    await db.insertInto("friendships").values({ user_a, user_b }).execute();
  }

  const friendCard = (page: FeedPage, account: Account) =>
    page.cards.find((card) => card.kind === "friend" && card.friend.id === account.id);

  const boardCard = (page: FeedPage, boardId: string) =>
    page.cards.find((card) => card.kind === "shared_board" && card.board?.id === boardId);

  const productsOn = (card: FeedCard | undefined) => card?.items.map((item) => item.product.id);

  async function clear() {
    const ids = [me, mark, maya, stranger].map((account) => account.id);
    await db.deleteFrom("boards").where("owner_id", "in", ids).execute();
    await db.deleteFrom("tags").where("user_id", "in", ids).execute();
    await db
      .deleteFrom("friendships")
      .where((eb) => eb.or([eb("user_a", "in", ids), eb("user_b", "in", ids)]))
      .execute();
    await lastSeen(null);
  }

  beforeAll(async () => {
    mock = await mockProviders();
    ({ app } = testApp(db, mock));
    await db
      .insertInto("sources")
      .values({ id: sourceId, kind: "shopify", name: "Feed Test", domain: `${sourceId}.example` })
      .execute();
    await db
      .insertInto("products")
      .values(
        products.map((id, i) => ({
          id,
          source_id: sourceId,
          external_id: `feed-${i}`,
          title: `Product ${i}`,
          store_name: "Feed Test Store",
          url: `https://feed.example/${i}`,
          price_cents: 1000 + i,
          currency: "USD",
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
        slug: `feed-test-${styleId.slice(-6)}`,
        name: "Minimal",
        kind: "style",
        status: "visible",
      })
      .execute();
    await db
      .insertInto("product_labels")
      .values({ product_id: coat, label_id: styleId, weight: 0.8, label_version: 1 })
      .execute();
    me = await signIn("Alex Viewer", null);
    mark = await signIn("Mark Rivera", "he/him");
    maya = await signIn("Maya Chen", null);
    stranger = await signIn("Sam Stranger", "she/her");
  });

  beforeEach(async () => {
    await clear();
    await befriend(me, mark);
    await befriend(me, maya);
  });

  afterAll(async () => {
    await clear();
    await db.deleteFrom("user").where("email", "in", emails).execute();
    await db.deleteFrom("product_labels").where("label_id", "=", styleId).execute();
    await db.deleteFrom("labels").where("id", "=", styleId).execute();
    await db.deleteFrom("products").where("source_id", "=", sourceId).execute();
    await db.deleteFrom("sources").where("id", "=", sourceId).execute();
    mock.restore();
    await db.destroy();
  });

  it("needs a session", async () => {
    expect((await app.request("/v1/feed")).status).toBe(401);
    expect((await app.request("/v1/feed/seen", { method: "POST" })).status).toBe(401);
  });

  describe("friend cards", () => {
    it("show each friend's 5 most recently added Tags across boards on one card", async () => {
      const market = await board(mark, "Weekend market", "friends");
      const desk = await board(mark, "Studio desk", "friends");
      const placements = [
        [coat, market, "2026-03-01T00:00:00Z"],
        [mug, desk, "2026-03-04T00:00:00Z"],
        [scarf, market, "2026-03-03T00:00:00Z"],
        [boots, desk, "2026-03-02T00:00:00Z"],
        [vase, market, "2026-02-27T00:00:00Z"],
        [lamp, desk, "2026-02-28T00:00:00Z"],
      ] as const;
      await sharedAt(market, "2026-01-01T00:00:00Z");
      await sharedAt(desk, "2026-01-01T00:00:00Z");
      for (const [product, on, at] of placements) {
        await placedAt(on, await tag(mark, product, [on]), at);
      }

      const page = await feed();
      expect(page.cards.filter((card) => card.kind === "friend")).toHaveLength(1);
      const card = friendCard(page, mark);
      expect(productsOn(card)).toEqual([mug, scarf, boots, coat, lamp]);
      expect(card?.items.map((item) => item.board.name)).toEqual([
        "Studio desk",
        "Weekend market",
        "Studio desk",
        "Weekend market",
        "Studio desk",
      ]);
      expect(card).toMatchObject({
        id: `friend:${mark.id}`,
        board: null,
        caption: null,
        activityAt: "2026-03-04T00:00:00.000Z",
        friend: { id: mark.id, name: "Mark Rivera", pronouns: "he/him" },
      });
    });

    it("put the friend with the newest Tag first, and a new Tag moves its card back up", async () => {
      const markBoard = await board(mark, "Mark's", "friends");
      const mayaBoard = await board(maya, "Maya's", "friends");
      await placedAt(markBoard, await tag(mark, coat, [markBoard]), "2026-03-02T00:00:00Z");
      await placedAt(mayaBoard, await tag(maya, mug, [mayaBoard]), "2026-03-01T00:00:00Z");
      const order = async () =>
        (await feed()).cards.filter((card) => card.kind === "friend").map((card) => card.friend.id);
      expect(await order()).toEqual([mark.id, maya.id]);

      await tag(maya, scarf, [mayaBoard]);
      expect(await order()).toEqual([maya.id, mark.id]);
    });

    it("mark what the viewer has tagged, in the existing card shape without a style label", async () => {
      const market = await board(mark, "Weekend market", "friends");
      await tag(mark, mug, [market]);
      await tag(mark, coat, [market]);
      await tag(me, coat, []);

      const items = friendCard(await feed(), mark)?.items ?? [];
      expect(items.map((item) => [item.product.id, item.product.tagged])).toEqual([
        [coat, true],
        [mug, false],
      ]);
      expect(Object.keys(items[0]?.product ?? {}).sort()).toEqual([
        "available",
        "brand",
        "currency",
        "id",
        "image",
        "priceCents",
        "store",
        "tagged",
        "title",
      ]);
      expect(JSON.stringify(items)).not.toContain("Minimal");
    });

    it("count an old Tag as new when it first lands on a friends-visible board", async () => {
      const shared = await board(mark, "Shared", "friends");
      await tag(mark, mug, [shared]);
      const hidden = await tag(mark, coat, []);
      await settle();
      await seen((await feed()).asOf);

      await addToBoard(mark, shared, hidden);
      const card = friendCard(await feed(), mark);
      expect(card?.unread).toBe(true);
      expect(productsOn(card)).toEqual([coat, mug]);
    });

    it("don't count filing a Tag on a second friends-visible board as new", async () => {
      const first = await board(mark, "First", "friends");
      const second = await board(mark, "Second", "friends");
      const tagId = await tag(mark, coat, [first]);
      await settle();
      const before = await feed();
      await seen(before.asOf);

      await addToBoard(mark, second, tagId);
      const card = friendCard(await feed(), mark);
      expect(card).toEqual({ ...friendCard(before, mark), unread: false });
      expect(card?.items).toHaveLength(1);
    });

    it.each(["move", "add"])(
      "don't count refiling a Tag between friends-visible boards as new (%s)",
      async (how) => {
        const first = await board(mark, "First", "friends");
        const second = await board(mark, "Second", "friends");
        await tag(mark, mug, [first]);
        const tagId = await tag(mark, coat, [first]);
        await settle();
        const before = await feed();
        await seen(before.asOf);

        if (how === "move") {
          const res = await call(mark, "PUT", `/tags/${tagId}/boards`, { boardIds: [second] });
          expect(res.status).toBe(200);
        } else {
          await addToBoard(mark, second, tagId);
          await call(mark, "DELETE", `/boards/${first}/items/${tagId}`);
        }

        const card = friendCard(await feed(), mark);
        expect(card).toMatchObject({
          unread: false,
          activityAt: friendCard(before, mark)?.activityAt,
        });
        expect(card?.items.map((item) => [item.product.id, item.board.name])).toEqual([
          [coat, "Second"],
          [mug, "First"],
        ]);
      },
    );

    it("count a Tag moved from a private board as new, whatever its time there", async () => {
      const secret = await board(mark, "Secret", "private");
      const shared = await board(mark, "Shared", "friends");
      await tag(mark, mug, [shared]);
      const tagId = await tag(mark, coat, [secret]);
      await settle();
      await seen((await feed()).asOf);

      const res = await call(mark, "PUT", `/tags/${tagId}/boards`, { boardIds: [shared] });
      expect(res.status).toBe(200);
      const card = friendCard(await feed(), mark);
      expect(card?.unread).toBe(true);
      expect(productsOn(card)).toEqual([coat, mug]);
    });

    it("don't carry a friends-visible time onto a private board", async () => {
      const shared = await board(mark, "Shared", "friends");
      const secret = await board(mark, "Secret", "private");
      const tagId = await tag(mark, coat, [shared]);
      await settle();
      await addToBoard(mark, secret, tagId);
      const rows = await db
        .selectFrom("board_items")
        .select(sql<boolean>`added_at > now() - interval '30 seconds'`.as("recent"))
        .where("tag_id", "=", tagId)
        .where("board_id", "=", secret)
        .execute();
      expect(rows).toEqual([{ recent: true }]);
    });

    it("don't treat the Tags of a board that turns friends-visible as new", async () => {
      const visible = await board(mark, "Visible", "friends");
      await sharedAt(visible, "2026-01-01T00:00:00Z");
      const older = await tag(mark, mug, [visible]);
      await placedAt(visible, older, "2026-02-01T00:00:00Z");
      const secret = await board(mark, "Secret", "private");
      for (const [product, at] of [
        [coat, "2026-03-01T00:00:00Z"],
        [scarf, "2026-03-02T00:00:00Z"],
      ] as const) {
        await placedAt(secret, await tag(mark, product, [secret]), at);
      }
      await lastSeen("2026-02-15T00:00:00Z");

      await setVisibility(mark, secret, "friends");
      const page = await feed();
      expect(boardCard(page, secret)?.unread).toBe(true);
      expect(friendCard(page, mark)).toMatchObject({
        unread: false,
        activityAt: "2026-03-02T00:00:00.000Z",
      });
      expect(page.cards[0]?.id).toBe(`board:${secret}`);
    });

    it("keep a Tag new on the board friends saw it on when its older private board is shared", async () => {
      const secret = await board(mark, "Secret", "private");
      const visible = await board(mark, "Visible", "friends");
      const tagId = await tag(mark, coat, [secret]);
      await placedAt(secret, tagId, "2026-01-01T00:00:00Z");
      await addToBoard(mark, visible, tagId);
      const before = friendCard(await feed(), mark);

      await setVisibility(mark, secret, "friends");
      expect(friendCard(await feed(), mark)).toEqual(before);
    });
  });

  describe("shared-board cards", () => {
    it("show the first 5 of the board's Tags, captioned with the friend's pronoun", async () => {
      const setup = await board(mark, "streaming setup", "private");
      for (const product of [lamp, mug, coat, vase, boots, scarf])
        await tag(mark, product, [setup]);
      expect((await feed()).cards).toEqual([]);

      await setVisibility(mark, setup, "friends");
      const card = boardCard(await feed(), setup);
      expect(card).toMatchObject({
        id: `board:${setup}`,
        board: { id: setup, name: "streaming setup" },
        caption: "Mark just shared his 'streaming setup' board",
        unread: true,
      });
      expect(productsOn(card)).toEqual([lamp, mug, coat, vase, boots]);
    });

    it('say "the board" when the friend set no pronouns', async () => {
      const setup = await board(maya, "streaming setup", "private");
      await tag(maya, lamp, [setup]);
      await setVisibility(maya, setup, "friends");
      expect(boardCard(await feed(), setup)?.caption).toBe(
        "Maya just shared the board 'streaming setup'",
      );
    });

    it("wait for an empty board's first Tag, and go when its last Tag is removed", async () => {
      const setup = await board(mark, "streaming setup", "friends");
      expect((await feed()).cards).toEqual([]);

      const tagId = await tag(mark, lamp, [setup]);
      expect(boardCard(await feed(), setup)).toBeDefined();

      await call(mark, "DELETE", `/boards/${setup}/items/${tagId}`);
      expect((await feed()).cards).toEqual([]);
    });

    it.each([
      ["she/her", "her"],
      ["They/Them", "their"],
      [" he, they", "his"],
    ])("read %s as %s", (pronouns, possessive) => {
      expect(sharedBoardCaption("Mark", pronouns, "Desk")).toBe(
        `Mark just shared ${possessive} 'Desk' board`,
      );
    });

    it.each([null, "", "ze/zir", "constructor", "/"])("use no pronoun for %j", (pronouns) => {
      expect(sharedBoardCaption("Mark", pronouns, "Desk")).toBe(
        "Mark just shared the board 'Desk'",
      );
    });
  });

  describe("unread", () => {
    it("marks everything unread before the first visit, then only what is newer", async () => {
      const markBoard = await board(mark, "Mark's", "friends");
      const mayaBoard = await board(maya, "Maya's", "friends");
      await tag(mark, coat, [markBoard]);
      await tag(maya, mug, [mayaBoard]);
      await settle();
      const first = await feed();
      expect(first.cards.map((card) => card.unread)).toEqual([true, true, true, true]);

      await seen(first.asOf);
      expect((await feed()).cards.map((card) => card.unread)).toEqual([false, false, false, false]);

      await tag(maya, scarf, [mayaBoard]);
      const unread = (await feed()).cards.filter((card) => card.unread).map((card) => card.id);
      expect(unread).toEqual([`friend:${maya.id}`]);
    });

    it("keeps a Tag added after the page was read unread", async () => {
      const markBoard = await board(mark, "Mark's", "friends");
      await tag(mark, coat, [markBoard]);
      const { asOf } = await feed();
      await tag(mark, mug, [markBoard]);
      await seen(asOf);
      expect(friendCard(await feed(), mark)?.unread).toBe(true);
    });

    it("never moves the last visit backwards or into the future", async () => {
      const markBoard = await board(mark, "Mark's", "friends");
      await tag(mark, coat, [markBoard]);
      await seen("2126-01-01T00:00:00Z");
      await seen("2020-01-01T00:00:00Z");
      expect(friendCard(await feed(), mark)?.unread).toBe(false);
      await tag(mark, mug, [markBoard]);
      expect(friendCard(await feed(), mark)?.unread).toBe(true);
    });

    it("rejects a body without a time", async () => {
      expect((await call(me, "POST", "/feed/seen", {})).status).toBe(400);
    });
  });

  describe("a Tag still being saved while the feed is read", () => {
    it("comes back unread after that read is marked seen", async () => {
      const markBoard = await board(mark, "Mark's", "friends");
      await tag(mark, coat, [markBoard]);
      await settle();
      const saving = await slowTag(mark, mug, markBoard);
      const during = await feed();
      expect(productsOn(friendCard(during, mark))).toEqual([coat]);
      await saving.commit();

      await seen(during.asOf);
      const card = friendCard(await feed(), mark);
      expect(card?.unread).toBe(true);
      expect(productsOn(card)).toEqual([mug, coat]);
    });

    it("doesn't take its card out of the scroll", async () => {
      const markBoard = await board(mark, "Mark's", "friends");
      const mayaBoard = await board(maya, "Maya's", "friends");
      await tag(mark, coat, [markBoard]);
      await settle();
      await tag(maya, scarf, [mayaBoard]);
      const saving = await slowTag(mark, mug, markBoard);
      const first = await feed(me, "?limit=2");
      expect(first.cards.map((card) => card.friend.id)).toEqual([maya.id, maya.id]);
      await saving.commit();

      const second = await feed(me, `?cursor=${first.nextCursor}`);
      expect(productsOn(friendCard(second, mark))).toEqual([coat]);
    });
  });

  describe("visibility", () => {
    it("never shows a Tag that is only in Tags or in private boards", async () => {
      const secret = await board(mark, "Secret", "private");
      const shared = await board(mark, "Shared", "friends");
      await tag(mark, coat, []);
      await tag(mark, mug, [secret]);
      expect((await feed()).cards).toEqual([]);

      await tag(mark, scarf, [shared]);
      const both = await tag(mark, boots, [secret, shared]);
      const page = await feed();
      expect(productsOn(friendCard(page, mark))).toEqual([boots, scarf]);
      expect(friendCard(page, mark)?.items.map((item) => item.board.name)).toEqual([
        "Shared",
        "Shared",
      ]);
      expect(JSON.stringify(page)).not.toContain("Secret");

      await call(mark, "DELETE", `/boards/${shared}/items/${both}`);
      expect(productsOn(friendCard(await feed(), mark))).toEqual([scarf]);
    });

    it("removes a board's Tags and its card on the next read once it is private", async () => {
      const shared = await board(mark, "Shared", "friends");
      const other = await board(mark, "Other", "friends");
      await tag(mark, coat, [shared]);
      await tag(mark, mug, [other]);
      expect(productsOn(friendCard(await feed(), mark))).toEqual([mug, coat]);

      await setVisibility(mark, shared, "private");
      const page = await feed();
      expect(productsOn(friendCard(page, mark))).toEqual([mug]);
      expect(boardCard(page, shared)).toBeUndefined();
    });

    it.each(["viewer", "friend"])(
      "removes every card on the next read once the %s unfriends",
      async (by) => {
        const shared = await board(mark, "Shared", "friends");
        await tag(mark, coat, [shared]);
        expect((await feed()).cards).toHaveLength(2);

        const [from, to] = by === "viewer" ? [me, mark] : [mark, me];
        expect((await call(from, "DELETE", `/friends/${to.id}`)).status).toBe(204);
        expect((await feed()).cards).toEqual([]);
      },
    );

    it("applies an unfriend to a page fetched with an earlier cursor", async () => {
      const shared = await board(mark, "Shared", "friends");
      await tag(mark, coat, [shared]);
      const { nextCursor } = await feed(me, "?limit=1");
      await call(mark, "DELETE", `/friends/${me.id}`);
      expect((await feed(me, `?cursor=${nextCursor}`)).cards).toEqual([]);
    });

    it("never shows strangers, friends of friends or the viewer's own Tags", async () => {
      await befriend(mark, stranger);
      await tag(stranger, coat, [await board(stranger, "Stranger's", "friends")]);
      await tag(me, mug, [await board(me, "Mine", "friends")]);
      expect((await feed()).cards).toEqual([]);
    });

    it("leaves out a board item whose Tag isn't the board owner's", async () => {
      const shared = await board(mark, "Shared", "friends");
      const foreign = await tag(stranger, coat, []);
      await db
        .insertInto("board_items")
        .values({ board_id: shared, tag_id: foreign, position: "a0" })
        .execute();
      await sharedAt(shared, "2026-01-01T00:00:00Z");
      expect((await feed()).cards).toEqual([]);
    });
  });

  it("tells no friends apart from friends with no activity", async () => {
    expect(await feed()).toMatchObject({ cards: [], hasFriends: true, nextCursor: null });
    expect(await feed(stranger)).toMatchObject({ cards: [], hasFriends: false });
  });

  describe("pages", () => {
    it("cover every card once in order, also when cards share a time", async () => {
      const at = "2026-03-01T00:00:00.123456Z";
      for (const [owner, name] of [
        [mark, "A"],
        [mark, "B"],
        [maya, "C"],
      ] as const) {
        const id = await board(owner, name, "friends");
        const product = { A: coat, B: mug, C: scarf }[name];
        await placedAt(id, await tag(owner, product, [id]), at);
        await sharedAt(id, at);
      }
      const all = (await feed()).cards.map((card) => card.id);
      expect(all).toHaveLength(5);

      const paged: string[] = [];
      let cursor: string | null = null;
      do {
        const page: FeedPage = await feed(me, `?limit=2${cursor ? `&cursor=${cursor}` : ""}`);
        paged.push(...page.cards.map((card) => card.id));
        cursor = page.nextCursor;
      } while (cursor);
      expect(paged).toEqual(all);
    });

    it("keep their unread dots and asOf after the first page is marked seen", async () => {
      const shared = await board(mark, "Shared", "friends");
      await tag(mark, coat, [shared]);
      const first = await feed(me, "?limit=1");
      await seen(first.asOf);
      const second = await feed(me, `?limit=1&cursor=${first.nextCursor}`);
      expect(second.cards.map((card) => card.unread)).toEqual([true]);
      expect(second.asOf).toBe(first.asOf);
    });

    it("keep a friend's card in place when they add a Tag or share a board mid-scroll", async () => {
      const markBoard = await board(mark, "Mark's", "friends");
      const secret = await board(mark, "Secret", "private");
      const mayaBoard = await board(maya, "Maya's", "friends");
      await tag(mark, coat, [markBoard]);
      await settle();
      await tag(maya, scarf, [mayaBoard]);
      await tag(mark, boots, [secret]);
      const first = await feed(me, "?limit=2");
      expect(first.cards.map((card) => card.friend.id)).toEqual([maya.id, maya.id]);

      await tag(mark, mug, [markBoard]);
      await setVisibility(mark, secret, "friends");

      const second = await feed(me, `?cursor=${first.nextCursor}`);
      expect(second.cards.map((card) => card.id)).toEqual([
        `friend:${mark.id}`,
        `board:${markBoard}`,
      ]);
      expect(productsOn(friendCard(second, mark))).toEqual([coat]);
    });

    it("include a card whose only Tag was added seconds before the first page", async () => {
      const markBoard = await board(mark, "Mark's", "friends");
      const mayaBoard = await board(maya, "Maya's", "friends");
      await tag(mark, coat, [markBoard]);
      await tag(maya, scarf, [mayaBoard]);
      const first = await feed(me, "?limit=2");
      expect(first.cards.map((card) => card.friend.id)).toEqual([maya.id, maya.id]);

      const second = await feed(me, `?cursor=${first.nextCursor}`);
      expect(friendCard(second, mark)).toBeDefined();
    });

    it("reject a cursor that isn't one", async () => {
      const cursor = (id: string) =>
        Buffer.from(JSON.stringify({ activityAt: 1, id, readAt: 1, seenAt: null })).toString(
          "base64url",
        );
      const status = async (value: string) =>
        (await call(me, "GET", `/feed?cursor=${value}`)).status;

      expect(await status("nope")).toBe(400);
      expect(await status(cursor("friend:"))).toBe(400);
      expect(await status(cursor(mark.id))).toBe(400);
      expect(await status(cursor(`user:${mark.id}`))).toBe(400);
      expect(await status(cursor(`friend:${mark.id}x`))).toBe(400);
      expect(await status(cursor(`friend:${mark.id}`))).toBe(200);
      expect(await status(cursor(`board:${mark.id}`))).toBe(200);
    });
  });

  it("keeps a Tag whose product is no longer listed or available", async () => {
    const shared = await board(mark, "Shared", "friends");
    await tag(mark, vase, [shared]);
    await db
      .updateTable("products")
      .set({ listed: false, availability: "unavailable", refreshed_at: sql`now()` })
      .where("id", "=", vase)
      .execute();
    expect(friendCard(await feed(), mark)?.items[0]?.product).toMatchObject({
      id: vase,
      available: false,
    });
    await db
      .updateTable("products")
      .set({ listed: true, availability: "available" })
      .where("id", "=", vase)
      .execute();
  });
});
