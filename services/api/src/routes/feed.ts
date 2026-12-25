import { z } from "@hono/zod-openapi";
import type { Auth } from "../auth/auth.js";
import { profileCardColumns, toProfileCard } from "../authz.js";
import type { Db } from "../db.js";
import {
  FEED_CARD_PRODUCTS,
  findFeedCards,
  loadFeedViewer,
  markFeedSeen,
  settledBefore,
  sharedBoardCaption,
  sharedBoardItems,
} from "../feed.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import { createRouter, defineRoute, sessionResponses, sessionSecurity } from "./define-route.js";
import {
  ProductCardSchema,
  productCardColumns,
  taggedProductIds,
  toProductCard,
} from "./product-card.js";
import { FriendSchema, toUserCard } from "./user-card.js";

const DEFAULT_PAGE_SIZE = 20;
const MAX_PAGE_SIZE = 50;

const feedBoardShape = {
  id: z.uuid(),
  name: z.string().openapi({ example: "Weekend market" }),
};

const FeedBoardSchema = z.object(feedBoardShape).openapi("FeedBoard", {
  description:
    "A friends-visible board the Tag is on, for \"From Maya's 'Weekend market'\" on Tag detail.",
});

const SharedBoardSchema = z.object(feedBoardShape).openapi("SharedBoard");

const FeedItemSchema = z
  .object({
    tagId: z.uuid().openapi({ description: "The friend's Tag." }),
    product: ProductCardSchema,
    board: FeedBoardSchema,
  })
  .openapi("FeedItem");

const FeedCardSchema = z
  .object({
    id: z.string().openapi({
      description: "Unique among the feed's cards and the same on every read.",
      example: "friend:01900000-0000-7000-8000-00000000a001",
    }),
    kind: z.enum(["friend", "shared_board"]).openapi({
      description:
        "`friend`: a friend's most recently added Tags across their friends-visible boards, one card per friend. `shared_board`: a board a friend made friends-visible.",
    }),
    friend: FriendSchema,
    board: SharedBoardSchema.nullable().openapi({
      description: "The shared board. Null on `friend` cards, whose Tags can be on several.",
    }),
    caption: z.string().nullable().openapi({
      description:
        "The line on a `shared_board` card, with a pronoun only when the friend set one. Null on `friend` cards.",
      example: "Mark just shared his 'streaming setup' board",
    }),
    items: z.array(FeedItemSchema).openapi({
      description: `1 to ${FEED_CARD_PRODUCTS} Tags: most recently added first on \`friend\` cards, in board order on \`shared_board\` cards.`,
    }),
    activityAt: z.iso.datetime().openapi({
      description:
        "When the newest Tag was added, or the board was shared. Cards are in this order.",
    }),
    unread: z.boolean().openapi({
      description: "Whether the card has something new since the viewer last saw the feed.",
    }),
  })
  .openapi("FeedCard");

const FeedPageSchema = z
  .object({
    cards: z.array(FeedCardSchema),
    hasFriends: z.boolean().openapi({
      description: "Tells the two empty states apart: no friends yet, or friends with no activity.",
    }),
    asOf: z.iso.datetime().openapi({
      description:
        "About 10 seconds before the first page was read, so a Tag still being saved then is newer. Send it with `POST /v1/feed/seen` once the viewer has seen the feed. Cards from those last seconds come back unread once more.",
    }),
    nextCursor: z
      .string()
      .nullable()
      .openapi({
        description:
          "Pass as `cursor` for the next page. Null on the last page. A card can repeat on a later page: drop cards whose `id` is already shown.",
      }),
  })
  .openapi("FeedPage");

const FeedSeenSchema = z
  .object({
    asOf: z.iso.datetime().openapi({ description: "`asOf` of the page the viewer saw." }),
  })
  .openapi("FeedSeen");

const timestamp = z.number().int().min(0).max(8.64e15);
const cursorSchema = z.object({
  activityAt: timestamp,
  id: z.templateLiteral([z.enum(["friend:", "board:"]), z.uuid()]),
  readAt: timestamp,
  seenAt: timestamp.nullable(),
});

type FeedCursor = z.infer<typeof cursorSchema>;

function encodeCursor(cursor: FeedCursor): string {
  return Buffer.from(JSON.stringify(cursor)).toString("base64url");
}

function decodeCursor(cursor: string): FeedCursor | null {
  try {
    const value: unknown = JSON.parse(Buffer.from(cursor, "base64url").toString());
    const parsed = cursorSchema.safeParse(value);
    return parsed.success ? parsed.data : null;
  } catch {
    return null;
  }
}

const getFeedRoute = defineRoute({
  method: "get",
  path: "/feed",
  operationId: "getFeed",
  tags: ["feed"],
  summary: "The Friends feed",
  description:
    "What friends added, newest first: one card per friend, plus a card for each board a friend shared (Q4, Q5). Computed on every read, so an unfriend, or a board made private, removes its cards at once. Tags that are only in private boards or on no board never appear.",
  security: sessionSecurity,
  request: {
    query: z.object({
      cursor: z
        .string()
        .refine((value) => decodeCursor(value) !== null, "Not a cursor from a feed page")
        .optional()
        .openapi({ description: "`nextCursor` from the previous page." }),
      limit: z.coerce.number().int().min(1).max(MAX_PAGE_SIZE).default(DEFAULT_PAGE_SIZE),
    }),
  },
  responses: {
    200: {
      description: "One page of the feed.",
      content: { "application/json": { schema: FeedPageSchema } },
    },
    ...sessionResponses,
  },
});

const postFeedSeenRoute = defineRoute({
  method: "post",
  path: "/feed/seen",
  operationId: "postFeedSeen",
  tags: ["feed"],
  summary: "Mark the Friends feed as seen",
  description:
    "Cards with nothing newer than `asOf` come back read. Never moves backwards, and pages already being scrolled keep their unread dots.",
  security: sessionSecurity,
  request: {
    body: { required: true, content: { "application/json": { schema: FeedSeenSchema } } },
  },
  responses: {
    204: { description: "The visit is recorded." },
    ...sessionResponses,
  },
});

/** What the feed routes are built from. */
export interface FeedRoutesDeps {
  db: Db;
  auth: Auth;
}

/**
 * Routes for `GET /v1/feed` and `POST /v1/feed/seen` (Tech Spec §5.5). Both need a session.
 *
 * @param deps - The database and the Better Auth instance.
 * @returns A router to mount under `/v1`.
 */
export function feedRoutes({ db, auth }: FeedRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/feed", requireSession(auth));
  router.use("/feed/*", requireSession(auth));

  return router
    .openapi(getFeedRoute, async (c) => {
      const viewerId = c.get("user").id;
      const query = c.req.valid("query");
      const cursor = query.cursor === undefined ? null : decodeCursor(query.cursor);
      const viewer = await loadFeedViewer(db, viewerId);
      const readAt = cursor ? new Date(cursor.readAt) : viewer.readAt;
      const seenAt = cursor ? cursor.seenAt : (viewer.seenAt?.getTime() ?? null);

      const { cards, more } = await findFeedCards(
        db,
        viewerId,
        readAt,
        cursor && { activityAt: new Date(cursor.activityAt), id: cursor.id },
        query.limit,
      );
      const last = cards.at(-1);
      const friendIds = [...new Set(cards.map((card) => card.friendId))];
      const [profiles, boardItems] = await Promise.all([
        friendIds.length === 0
          ? []
          : db
              .selectFrom("profiles")
              .select([...profileCardColumns, "profiles.pronouns"])
              .where("profiles.user_id", "in", friendIds)
              .execute(),
        sharedBoardItems(
          db,
          viewerId,
          cards.flatMap((card) => (card.kind === "shared_board" ? [card.board.id] : [])),
        ),
      ]);
      const friends = new Map(
        profiles.map((row) => [
          row.user_id,
          { ...toUserCard(toProfileCard(row)), pronouns: row.pronouns },
        ]),
      );
      const itemsOf = new Map(
        cards.map((card) => [
          card.id,
          card.kind === "friend" ? card.items : (boardItems.get(card.board.id) ?? []),
        ]),
      );

      const productIds = [
        ...new Set([...itemsOf.values()].flatMap((items) => items.map((item) => item.productId))),
      ];
      const [products, tagged] = await Promise.all([
        productIds.length === 0
          ? []
          : db
              .selectFrom("products")
              .select(productCardColumns)
              .where("id", "in", productIds)
              .execute(),
        taggedProductIds(db, viewerId, productIds),
      ]);
      const productCards = new Map(
        products.map((row) => [row.id, toProductCard(row, tagged.has(row.id))]),
      );

      return c.json(
        {
          cards: cards.flatMap((card) => {
            const friend = friends.get(card.friendId);
            const items = (itemsOf.get(card.id) ?? []).flatMap(({ tagId, productId, board }) => {
              const product = productCards.get(productId);
              return product ? [{ tagId, product, board }] : [];
            });
            if (!friend || items.length === 0) return [];
            const board = card.kind === "shared_board" ? card.board : null;
            return [
              {
                id: card.id,
                kind: card.kind,
                friend,
                board,
                caption: board && sharedBoardCaption(friend.name, friend.pronouns, board.name),
                items,
                activityAt: card.activityAt.toISOString(),
                unread: card.newsAt !== null && card.newsAt.getTime() > (seenAt ?? 0),
              },
            ];
          }),
          hasFriends: viewer.hasFriends,
          asOf: settledBefore(readAt).toISOString(),
          nextCursor:
            more && last
              ? encodeCursor({
                  activityAt: last.activityAt.getTime(),
                  id: last.id,
                  readAt: readAt.getTime(),
                  seenAt,
                })
              : null,
        },
        200,
      );
    })
    .openapi(postFeedSeenRoute, async (c) => {
      await markFeedSeen(db, c.get("user").id, new Date(c.req.valid("json").asOf));
      return c.body(null, 204);
    });
}
