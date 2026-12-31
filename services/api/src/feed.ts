import { type RawBuilder, type SqlBool, sql } from "kysely";
import { friendIds, friendsBoards } from "./authz.js";
import { byteOrder } from "./board-items.js";
import type { Db } from "./db.js";

/** Most products one card in the Friends feed shows (Q4, Q5). */
export const FEED_CARD_PRODUCTS = 5;

const SETTLED_AFTER_MS = 10_000;

/**
 * The latest time by which every write a read could have missed has finished. A Tag's times are
 * from when its transaction began, so one still being saved during the read is newer than this.
 *
 * @param readAt - When the feed was read.
 * @returns About 10 seconds earlier.
 */
export function settledBefore(readAt: Date): Date {
  return new Date(Math.max(0, readAt.getTime() - SETTLED_AFTER_MS));
}

/** One friend's Tag on a card, with a friends-visible board it is on. */
export interface FeedItem {
  tagId: string;
  productId: string;
  board: { id: string; name: string };
}

/** Identifies a card: its kind, then the friend's or the board's id. */
export type FeedCardId = `friend:${string}` | `board:${string}`;

interface FeedCardBase {
  /** Unique among the feed's cards and the same on every read. */
  id: FeedCardId;
  friendId: string;
  activityAt: Date;
  /** When the card last had something new for the unread dot, or null when nothing on it is news. */
  newsAt: Date | null;
}

/** A friend's most recently added Tags across their friends-visible boards (Q4). */
export interface FriendCard extends FeedCardBase {
  kind: "friend";
  items: FeedItem[];
}

/** A board a friend made friends-visible (Q5). */
export interface SharedBoardCard extends FeedCardBase {
  kind: "shared_board";
  board: { id: string; name: string };
}

/** A card of the Friends feed before its products and profile are loaded. */
export type FeedCard = FriendCard | SharedBoardCard;

/** Where a page of the feed ended: the last card's place in the order. */
export interface FeedPosition {
  activityAt: Date;
  id: FeedCardId;
}

/** What the feed needs to know about the viewer before finding cards. */
export interface FeedViewer {
  /** The database's time, read before any card. */
  readAt: Date;
  seenAt: Date | null;
  hasFriends: boolean;
}

function milliseconds(column: string): RawBuilder<Date> {
  return sql<Date>`date_trunc('milliseconds', ${sql.ref(column)})`;
}

/**
 * Reads the viewer's last visit to the feed and whether they have friends.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @returns The viewer's feed state.
 */
export async function loadFeedViewer(db: Db, viewerId: string): Promise<FeedViewer> {
  const row = await db
    .selectNoFrom((eb) => [
      sql<Date>`date_trunc('milliseconds', now())`.as("read_at"),
      eb
        .selectFrom("profiles")
        .select(milliseconds("profiles.feed_seen_at").as("seen_at"))
        .where("profiles.user_id", "=", viewerId)
        .as("seen_at"),
      eb.exists(friendIds(db, viewerId)).as("has_friends"),
    ])
    .executeTakeFirstOrThrow();
  return { readAt: row.read_at, seenAt: row.seen_at, hasFriends: Boolean(row.has_friends) };
}

const visibleSince = sql<Date>`date_trunc('milliseconds', greatest(board_items.added_at, boards.shared_at))`;

async function friendCards(db: Db, viewerId: string, until: Date): Promise<FriendCard[]> {
  const rows = await db
    .with("placed", () =>
      friendsBoards(db, viewerId)
        .innerJoin("board_items", "board_items.board_id", "boards.id")
        .innerJoin("tags", (join) =>
          join
            .onRef("tags.id", "=", "board_items.tag_id")
            .onRef("tags.user_id", "=", "boards.owner_id"),
        )
        .innerJoin("catalog_products as products", "products.id", "tags.product_id")
        .where("products.brand_hidden", "=", false)
        .where(sql<SqlBool>`${visibleSince} <= ${until}`)
        .distinctOn("tags.id")
        .select([
          "tags.id as tag_id",
          "tags.user_id",
          "tags.product_id",
          "boards.id as board_id",
          "boards.name as board_name",
          milliseconds("board_items.added_at").as("added_at"),
          sql<boolean>`board_items.added_at >= coalesce(boards.shared_at, board_items.added_at)`.as(
            "news",
          ),
        ])
        .orderBy("tags.id")
        .orderBy(sql`greatest(board_items.added_at, boards.shared_at)`)
        .orderBy("boards.id"),
    )
    .with("ranked", (qb) =>
      qb
        .selectFrom("placed")
        .selectAll()
        .select((eb) =>
          eb.fn
            .agg<string>("row_number")
            .over((over) =>
              over.partitionBy("user_id").orderBy("added_at", "desc").orderBy("tag_id", "desc"),
            )
            .as("rank"),
        ),
    )
    .selectFrom("ranked")
    .selectAll()
    .where("rank", "<=", String(FEED_CARD_PRODUCTS))
    .orderBy("user_id")
    .orderBy("rank")
    .execute();

  const cards = new Map<string, FriendCard>();
  for (const row of rows) {
    const card: FriendCard = cards.get(row.user_id) ?? {
      kind: "friend",
      id: `friend:${row.user_id}`,
      friendId: row.user_id,
      activityAt: row.added_at,
      newsAt: null,
      items: [],
    };
    card.items.push({
      tagId: row.tag_id,
      productId: row.product_id,
      board: { id: row.board_id, name: row.board_name },
    });
    if (row.news) card.newsAt ??= row.added_at;
    cards.set(row.user_id, card);
  }
  return [...cards.values()];
}

async function sharedBoardCards(
  db: Db,
  viewerId: string,
  readAt: Date,
  after: FeedPosition | null,
  limit: number,
): Promise<SharedBoardCard[]> {
  const sharedAt = milliseconds("boards.shared_at");
  const cardId = sql<string>`('board:' || boards.id::text) collate "C"`;
  const rows = await friendsBoards(db, viewerId)
    .select(["boards.id", "boards.name", "boards.owner_id", sharedAt.as("shared_at")])
    .where(sharedAt, "<=", readAt)
    .where((eb) =>
      eb.exists(
        eb
          .selectFrom("board_items")
          .innerJoin("tags", "tags.id", "board_items.tag_id")
          .innerJoin("catalog_products as products", "products.id", "tags.product_id")
          .select(eb.lit(1).as("one"))
          .whereRef("board_items.board_id", "=", "boards.id")
          .whereRef("tags.user_id", "=", "boards.owner_id")
          .where("products.brand_hidden", "=", false),
      ),
    )
    .$if(after !== null, (qb) => {
      const { activityAt, id } = after as FeedPosition;
      return qb.where(sql<SqlBool>`(${sharedAt}, ${cardId}) < (${activityAt}, ${id})`);
    })
    .orderBy(sharedAt, "desc")
    .orderBy("boards.id", "desc")
    .limit(limit)
    .execute();
  return rows.map((row) => ({
    kind: "shared_board",
    id: `board:${row.id}`,
    friendId: row.owner_id,
    activityAt: row.shared_at,
    newsAt: row.shared_at,
    board: { id: row.id, name: row.name },
  }));
}

function newestFirst(a: FeedPosition, b: FeedPosition): number {
  const byTime = b.activityAt.getTime() - a.activityAt.getTime();
  if (byTime !== 0) return byTime;
  return a.id < b.id ? 1 : a.id > b.id ? -1 : 0;
}

async function friendCardsAfter(
  db: Db,
  viewerId: string,
  readAt: Date,
  after: FeedPosition,
): Promise<FriendCard[]> {
  const follows = (card: FriendCard) => newestFirst(after, card) < 0;
  const settledAt = settledBefore(readAt);
  const cards = await friendCards(db, viewerId, readAt);
  const passed = new Set(
    cards.filter((card) => !follows(card) && card.activityAt > settledAt).map((card) => card.id),
  );
  if (passed.size === 0) return cards.filter(follows);
  const settled = await friendCards(db, viewerId, settledAt);
  return [...cards, ...settled.filter((card) => passed.has(card.id))].filter(follows);
}

/**
 * Finds one page of the viewer's Friends feed (Tech Spec §5.5), newest activity first, computed
 * from what friends may see right now.
 *
 * A Tag counts from when it was added to the friends-visible board where friends could first see
 * it, so filing it on a second one, or moving it to another, changes nothing. Tags that became visible because their whole
 * board was shared keep the time they were added and are not news: the shared-board card is.
 *
 * Every page counts only what was visible when the first one was read, so new activity doesn't
 * move a card out of the scroll. A Tag that was still being saved then may already have moved its
 * card above `after`; that card comes in the place it had without it. So a friend's card can
 * repeat on a later page, also when its newest Tag is removed, but none is skipped.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @param readAt - When the first page was read.
 * @param after - Where the previous page ended, or null for the first page.
 * @param limit - Most cards to return.
 * @returns The cards, and whether more follow.
 */
export async function findFeedCards(
  db: Db,
  viewerId: string,
  readAt: Date,
  after: FeedPosition | null,
  limit: number,
): Promise<{ cards: FeedCard[]; more: boolean }> {
  const [friends, boards] = await Promise.all([
    after ? friendCardsAfter(db, viewerId, readAt, after) : friendCards(db, viewerId, readAt),
    sharedBoardCards(db, viewerId, readAt, after, limit + 1),
  ]);
  const cards: FeedCard[] = [...friends, ...boards].sort(newestFirst);
  return { cards: cards.slice(0, limit), more: cards.length > limit };
}

/**
 * The first Tags of some of the viewer's friends' boards, in board order, for shared-board cards.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @param boardIds - The boards. Ones the viewer may no longer see are left out.
 * @returns Up to {@link FEED_CARD_PRODUCTS} items per board, keyed by board id.
 */
export async function sharedBoardItems(
  db: Db,
  viewerId: string,
  boardIds: string[],
): Promise<Map<string, FeedItem[]>> {
  const items = new Map<string, FeedItem[]>();
  if (boardIds.length === 0) return items;
  const rows = await db
    .with("ranked", () =>
      friendsBoards(db, viewerId)
        .innerJoin("board_items", "board_items.board_id", "boards.id")
        .innerJoin("tags", (join) =>
          join
            .onRef("tags.id", "=", "board_items.tag_id")
            .onRef("tags.user_id", "=", "boards.owner_id"),
        )
        .innerJoin("catalog_products as products", "products.id", "tags.product_id")
        .where("products.brand_hidden", "=", false)
        .where("boards.id", "in", boardIds)
        .select((eb) => [
          "boards.id as board_id",
          "boards.name as board_name",
          "tags.id as tag_id",
          "tags.product_id",
          eb.fn
            .agg<string>("row_number")
            .over((over) =>
              over
                .partitionBy("boards.id")
                .orderBy(byteOrder("board_items.position"))
                .orderBy("board_items.tag_id"),
            )
            .as("rank"),
        ]),
    )
    .selectFrom("ranked")
    .selectAll()
    .where("rank", "<=", String(FEED_CARD_PRODUCTS))
    .orderBy("board_id")
    .orderBy("rank")
    .execute();
  for (const row of rows) {
    const board = items.get(row.board_id) ?? [];
    board.push({
      tagId: row.tag_id,
      productId: row.product_id,
      board: { id: row.board_id, name: row.board_name },
    });
    items.set(row.board_id, board);
  }
  return items;
}

/**
 * Records that the viewer has seen the feed as it was at a moment, so only newer cards come back
 * unread. Never moves backwards or past the present.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @param asOf - The `asOf` of the page the viewer saw.
 */
export async function markFeedSeen(db: Db, viewerId: string, asOf: Date): Promise<void> {
  await db
    .updateTable("profiles")
    .set({ feed_seen_at: sql<Date>`greatest(feed_seen_at, least(${asOf}::timestamptz, now()))` })
    .where("user_id", "=", viewerId)
    .execute();
}

const possessives: Record<string, string> = {
  he: "his",
  him: "his",
  his: "his",
  she: "her",
  her: "her",
  hers: "her",
  they: "their",
  them: "their",
  their: "their",
  theirs: "their",
};

/**
 * The line on a shared-board card (Q5). Uses the possessive of the friend's first listed pronoun,
 * and "the board" when none is set or it isn't one we know.
 *
 * @example `Mark just shared his 'streaming setup' board`
 * @param name - The friend's name, shortened to its first word.
 * @param pronouns - The friend's pronouns as they typed them, or null.
 * @param boardName - The board's name.
 * @returns The caption.
 */
export function sharedBoardCaption(name: string, pronouns: string | null, boardName: string) {
  const firstName = name.trim().split(/\s+/)[0];
  const pronoun = pronouns?.toLowerCase().match(/\p{L}+/u)?.[0] ?? "";
  const possessive = Object.hasOwn(possessives, pronoun) ? possessives[pronoun] : null;
  return possessive
    ? `${firstName} just shared ${possessive} '${boardName}' board`
    : `${firstName} just shared the board '${boardName}'`;
}
