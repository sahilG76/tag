import { z } from "@hono/zod-openapi";
import { generateKeyBetween } from "fractional-indexing";
import { type ExpressionBuilder, type Kysely, sql } from "kysely";
import { jsonArrayFrom } from "kysely/helpers/postgres";
import type { Auth } from "../auth/auth.js";
import { ownTags, visibleBoardItems, visibleBoards } from "../authz.js";
import {
  appendToBoards,
  BOARD_TAG_LIMIT,
  BoardFullError,
  byteOrder,
  lockOwnBoards,
  touchBoards,
} from "../board-items.js";
import type { Database, Db } from "../db.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import {
  createRouter,
  defineRoute,
  NotFoundSchema,
  sessionResponses,
  sessionSecurity,
} from "./define-route.js";
import {
  ProductCardSchema,
  ProductImageSchema,
  productCardColumns,
  taggedProductIds,
  toProductCard,
} from "./product-card.js";

/** Most Tags one page of `GET /v1/boards/{id}` returns. */
export const BOARD_PAGE_LIMIT = 100;

const COVER_SIZE = 3;

const visibilities = ["private", "friends"] as const;

const BoardNameSchema = z
  .string()
  .trim()
  .min(1)
  .max(60)
  .openapi({ description: "Needn't be unique.", example: "Summer linen" });

/** A board as board lists show it. */
export const BoardSchema = z
  .object({
    id: z.uuid(),
    name: z.string().openapi({ example: "Summer linen" }),
    visibility: z.enum(visibilities).openapi({
      description: "`private`: only the owner sees it. `friends`: the owner's friends see it too.",
    }),
    tagCount: z.number().int().openapi({ example: 7 }),
    cover: z.array(ProductImageSchema).openapi({
      description: `Main photos of the board's first ${COVER_SIZE} Tags in board order, for the cover collage. Tags without a photo are skipped.`,
    }),
    createdAt: z.iso.datetime(),
    updatedAt: z.iso.datetime().openapi({ description: "When the board's Tags last changed." }),
  })
  .openapi("Board");

type Board = z.infer<typeof BoardSchema>;

const BoardOwnerSchema = z
  .object({
    userId: z.uuid(),
    username: z.string(),
    name: z.string(),
    photoKey: z.string().nullable(),
  })
  .openapi("BoardOwner");

const BoardItemSchema = z
  .object({
    tagId: z.uuid(),
    product: ProductCardSchema,
    addedAt: z.iso.datetime().openapi({
      description:
        "When the Tag was added. On a friends-visible board, a Tag that was already on another one keeps the time it was added there.",
    }),
  })
  .openapi("BoardItem");

const BoardPageSchema = z
  .object({
    board: BoardSchema.extend({ owner: BoardOwnerSchema }),
    items: z.array(BoardItemSchema).openapi({ description: "The board's Tags in board order." }),
    nextCursor: z
      .string()
      .nullable()
      .openapi({ description: "Pass as `cursor` for the next page. Null on the last page." }),
  })
  .openapi("BoardPage");

const BoardsSchema = z.object({ boards: z.array(BoardSchema) }).openapi("Boards");

const PlaceAfterSchema = z
  .object({
    after: z.uuid().nullable().default(null).openapi({
      description: "The sibling to place it right after. Null or left out places it first.",
    }),
  })
  .openapi("PlaceAfter");

const BoardErrorSchema = z
  .object({
    error: z.enum(["unknown_tag", "board_full", "unknown_sibling"]),
  })
  .openapi("BoardError");

const BoardIdParamsSchema = z.object({
  id: z.uuid().openapi({ param: { name: "id", in: "path" } }),
});

const BoardItemParamsSchema = BoardIdParamsSchema.extend({
  tagId: z.uuid().openapi({ param: { name: "tagId", in: "path" } }),
});

const boardNotFound = {
  404: {
    description: "The viewer has no board with this id.",
    content: { "application/json": { schema: NotFoundSchema } },
  },
} as const;

const listMyBoardsRoute = defineRoute({
  method: "get",
  path: "/me/boards",
  operationId: "listMyBoards",
  tags: ["boards"],
  summary: "List the viewer's boards",
  description:
    "Every board the viewer owns. `recent` puts the board whose Tags changed most recently first; `custom` is the order set with `PUT /v1/boards/{id}/position` (Q14).",
  security: sessionSecurity,
  request: {
    query: z.object({ sort: z.enum(["recent", "custom"]).default("recent") }),
  },
  responses: {
    200: {
      description: "The boards.",
      content: { "application/json": { schema: BoardsSchema } },
    },
    ...sessionResponses,
  },
});

const postBoardRoute = defineRoute({
  method: "post",
  path: "/boards",
  operationId: "postBoard",
  tags: ["boards"],
  summary: "Create a board",
  description:
    "New boards start empty, first in the Custom order, and private unless `visibility` says otherwise.",
  security: sessionSecurity,
  request: {
    body: {
      required: true,
      content: {
        "application/json": {
          schema: z
            .object({ name: BoardNameSchema, visibility: z.enum(visibilities).default("private") })
            .openapi("PostBoard"),
        },
      },
    },
  },
  responses: {
    201: {
      description: "The new board.",
      content: { "application/json": { schema: BoardSchema } },
    },
    ...sessionResponses,
  },
});

const patchBoardRoute = defineRoute({
  method: "patch",
  path: "/boards/{id}",
  operationId: "patchBoard",
  tags: ["boards"],
  summary: "Rename a board or change who can see it",
  description:
    "Fields left out stay as they are. The first time a board is friends-visible with at least one Tag, it is marked shared for the Friends feed (Q5).",
  security: sessionSecurity,
  request: {
    params: BoardIdParamsSchema,
    body: {
      required: true,
      content: {
        "application/json": {
          schema: z
            .object({
              name: BoardNameSchema.optional(),
              visibility: z.enum(visibilities).optional(),
            })
            .openapi("PatchBoard"),
        },
      },
    },
  },
  responses: {
    200: {
      description: "The board after the change.",
      content: { "application/json": { schema: BoardSchema } },
    },
    ...sessionResponses,
    ...boardNotFound,
  },
});

const deleteBoardRoute = defineRoute({
  method: "delete",
  path: "/boards/{id}",
  operationId: "deleteBoard",
  tags: ["boards"],
  summary: "Delete a board",
  description: "Its Tags stay in the viewer's Tags and on their other boards (Q11).",
  security: sessionSecurity,
  request: { params: BoardIdParamsSchema },
  responses: {
    204: { description: "The board is gone." },
    ...sessionResponses,
    ...boardNotFound,
  },
});

const putBoardPositionRoute = defineRoute({
  method: "put",
  path: "/boards/{id}/position",
  operationId: "putBoardPosition",
  tags: ["boards"],
  summary: "Move a board in the Custom order",
  security: sessionSecurity,
  request: {
    params: BoardIdParamsSchema,
    body: { required: true, content: { "application/json": { schema: PlaceAfterSchema } } },
  },
  responses: {
    204: { description: "The board is moved." },
    ...sessionResponses,
    ...boardNotFound,
    422: {
      description: "`after` isn't another of the viewer's boards.",
      content: { "application/json": { schema: BoardErrorSchema } },
    },
  },
});

const getBoardRoute = defineRoute({
  method: "get",
  path: "/boards/{id}",
  operationId: "getBoard",
  tags: ["boards"],
  summary: "Open a board",
  description:
    "The viewer's own board, or a friend's friends-visible board. Cards' `tagged` is for the viewer.",
  security: sessionSecurity,
  request: {
    params: BoardIdParamsSchema,
    query: z.object({
      cursor: z
        .string()
        .refine((value) => decodeItemCursor(value) !== null, "Not a cursor from a board page")
        .optional()
        .openapi({ description: "`nextCursor` from the previous page." }),
      limit: z.coerce.number().int().min(1).max(BOARD_PAGE_LIMIT).default(50),
    }),
  },
  responses: {
    200: {
      description: "The board and one page of its Tags.",
      content: { "application/json": { schema: BoardPageSchema } },
    },
    ...sessionResponses,
    404: {
      description:
        "No board with this id that the viewer may see, such as one made private or whose owner unfriended the viewer.",
      content: { "application/json": { schema: NotFoundSchema } },
    },
  },
});

const postBoardItemsRoute = defineRoute({
  method: "post",
  path: "/boards/{id}/items",
  operationId: "postBoardItems",
  tags: ["boards"],
  summary: "Add Tags to a board",
  description:
    "Appends the viewer's Tags to the end of the board in the given order, from the Add Tags picker. Tags already on the board stay where they are.",
  security: sessionSecurity,
  request: {
    params: BoardIdParamsSchema,
    body: {
      required: true,
      content: {
        "application/json": {
          schema: z
            .object({ tagIds: z.array(z.uuid()).min(1).max(BOARD_TAG_LIMIT) })
            .openapi("PostBoardItems"),
        },
      },
    },
  },
  responses: {
    200: {
      description: "How many Tags were added.",
      content: {
        "application/json": {
          schema: z.object({ added: z.number().int() }).openapi("BoardItemsAdded"),
        },
      },
    },
    ...sessionResponses,
    ...boardNotFound,
    422: {
      description: `A Tag isn't the viewer's (\`unknown_tag\`), or the board would hold more than ${BOARD_TAG_LIMIT} Tags (\`board_full\`).`,
      content: { "application/json": { schema: BoardErrorSchema } },
    },
  },
});

const deleteBoardItemRoute = defineRoute({
  method: "delete",
  path: "/boards/{id}/items/{tagId}",
  operationId: "deleteBoardItem",
  tags: ["boards"],
  summary: "Remove a Tag from a board",
  description: "The Tag stays in the viewer's Tags and on their other boards.",
  security: sessionSecurity,
  request: { params: BoardItemParamsSchema },
  responses: {
    204: { description: "The Tag is off the board." },
    ...sessionResponses,
    404: {
      description: "The viewer has no board with this id, or the Tag isn't on it.",
      content: { "application/json": { schema: NotFoundSchema } },
    },
  },
});

const putBoardItemPositionRoute = defineRoute({
  method: "put",
  path: "/boards/{id}/items/{tagId}/position",
  operationId: "putBoardItemPosition",
  tags: ["boards"],
  summary: "Move a Tag within a board",
  security: sessionSecurity,
  request: {
    params: BoardItemParamsSchema,
    body: { required: true, content: { "application/json": { schema: PlaceAfterSchema } } },
  },
  responses: {
    204: { description: "The Tag is moved." },
    ...sessionResponses,
    404: {
      description: "The viewer has no board with this id, or the Tag isn't on it.",
      content: { "application/json": { schema: NotFoundSchema } },
    },
    422: {
      description: "`after` isn't another Tag on this board.",
      content: { "application/json": { schema: BoardErrorSchema } },
    },
  },
});

function boardItemsOfOwner(eb: ExpressionBuilder<Database, "boards">) {
  return eb
    .selectFrom("board_items")
    .innerJoin("tags", "tags.id", "board_items.tag_id")
    .whereRef("board_items.board_id", "=", "boards.id")
    .whereRef("tags.user_id", "=", "boards.owner_id");
}

/**
 * The columns {@link toBoard} reads, with the Tag count and cover, for queries over `boards`.
 *
 * @param eb - The query's expression builder.
 * @returns The selections.
 */
export function boardColumns(eb: ExpressionBuilder<Database, "boards">) {
  return [
    "boards.id",
    "boards.name",
    "boards.visibility",
    eb.ref("boards.created_at").$castTo<Date>().as("created_at"),
    eb.ref("boards.updated_at").$castTo<Date>().as("updated_at"),
    boardItemsOfOwner(eb)
      .select((count) => count.fn.countAll<string>().as("count"))
      .as("tag_count"),
    jsonArrayFrom(
      boardItemsOfOwner(eb)
        .innerJoin("catalog_products as products", "products.id", "tags.product_id")
        .select(["products.image_key", "products.image_w", "products.image_h", "products.blurhash"])
        .where("products.image_key", "is not", null)
        .orderBy(byteOrder("board_items.position"))
        .orderBy("board_items.tag_id")
        .limit(COVER_SIZE),
    ).as("cover"),
  ] as const;
}

interface BoardRow {
  id: string;
  name: string;
  visibility: "private" | "friends";
  created_at: Date;
  updated_at: Date;
  tag_count: string | null;
  cover: {
    image_key: string | null;
    image_w: number | null;
    image_h: number | null;
    blurhash: string | null;
  }[];
}

/**
 * Shapes a row of {@link boardColumns} as a {@link BoardSchema}.
 *
 * @param row - The row.
 * @returns The board.
 */
export function toBoard(row: BoardRow): Board {
  return {
    id: row.id,
    name: row.name,
    visibility: row.visibility,
    tagCount: Number(row.tag_count ?? 0),
    cover: row.cover.flatMap((image) =>
      image.image_key && image.image_w && image.image_h
        ? [
            {
              key: image.image_key,
              width: image.image_w,
              height: image.image_h,
              blurhash: image.blurhash,
            },
          ]
        : [],
    ),
    createdAt: row.created_at.toISOString(),
    updatedAt: row.updated_at.toISOString(),
  };
}

/**
 * Reads the viewer's own boards, in the order of `boardIds`.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @param boardIds - The viewer's boards to read.
 * @returns The boards that exist, as clients receive them.
 */
export async function loadOwnBoards(db: Db, viewerId: string, boardIds: string[]) {
  if (boardIds.length === 0) return [];
  const rows = await visibleBoards(db, viewerId)
    .select(boardColumns)
    .where("boards.owner_id", "=", viewerId)
    .where("boards.id", "in", boardIds)
    .execute();
  const byId = new Map(rows.map((row) => [row.id, toBoard(row)]));
  return boardIds.flatMap((id) => byId.get(id) ?? []);
}

async function loadOwnBoard(db: Db, viewerId: string, boardId: string) {
  const [board] = await loadOwnBoards(db, viewerId, [boardId]);
  return board;
}

function encodeItemCursor(position: string, tagId: string) {
  return Buffer.from(JSON.stringify([position, tagId])).toString("base64url");
}

function decodeItemCursor(cursor: string): [string, string] | null {
  try {
    const value: unknown = JSON.parse(Buffer.from(cursor, "base64url").toString());
    const parsed = z.tuple([z.string(), z.uuid()]).safeParse(value);
    return parsed.success ? parsed.data : null;
  } catch {
    return null;
  }
}

async function lockBoardOrder(trx: Kysely<Database>, ownerId: string) {
  await sql`select pg_advisory_xact_lock(hashtext(${ownerId}))`.execute(trx);
}

async function lockOwnBoard(trx: Kysely<Database>, viewerId: string, boardId: string) {
  const [owned] = await lockOwnBoards(trx, viewerId, [boardId]);
  return owned !== undefined;
}

async function keyAfterBoard(
  trx: Kysely<Database>,
  viewerId: string,
  movingId: string,
  after: string | null,
) {
  const siblings = trx
    .selectFrom("boards")
    .select("position")
    .where("owner_id", "=", viewerId)
    .where("id", "!=", movingId);
  let prev: string | null = null;
  if (after) {
    const anchor = await siblings.where("id", "=", after).executeTakeFirst();
    if (!anchor) return undefined;
    prev = anchor.position;
  }
  const next = await siblings
    .$if(prev !== null, (qb) => qb.where(byteOrder("position"), ">", prev as string))
    .orderBy(byteOrder("position"))
    .limit(1)
    .executeTakeFirst();
  return generateKeyBetween(prev, next?.position ?? null);
}

async function keyAfterItem(
  trx: Kysely<Database>,
  boardId: string,
  movingId: string,
  after: string | null,
) {
  const siblings = trx
    .selectFrom("board_items")
    .select("position")
    .where("board_id", "=", boardId)
    .where("tag_id", "!=", movingId);
  let prev: string | null = null;
  if (after) {
    const anchor = await siblings.where("tag_id", "=", after).executeTakeFirst();
    if (!anchor) return undefined;
    prev = anchor.position;
  }
  const next = await siblings
    .$if(prev !== null, (qb) => qb.where(byteOrder("position"), ">", prev as string))
    .orderBy(byteOrder("position"))
    .limit(1)
    .executeTakeFirst();
  return generateKeyBetween(prev, next?.position ?? null);
}

/** What the board routes are built from. */
export interface BoardRoutesDeps {
  db: Db;
  auth: Auth;
}

/**
 * Routes for boards and their Tags (Tech Spec §5.3): `GET /v1/me/boards`, `POST /v1/boards`,
 * `PATCH`/`DELETE`/`GET /v1/boards/{id}`, `PUT /v1/boards/{id}/position`,
 * `POST /v1/boards/{id}/items`, `DELETE /v1/boards/{id}/items/{tagId}` and
 * `PUT /v1/boards/{id}/items/{tagId}/position`. All need a session.
 *
 * @param deps - The database and the Better Auth instance.
 * @returns A router to mount under `/v1`.
 */
export function boardRoutes({ db, auth }: BoardRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/boards", requireSession(auth));
  router.use("/boards/*", requireSession(auth));
  router.use("/me/boards", requireSession(auth));

  return router
    .openapi(listMyBoardsRoute, async (c) => {
      const viewerId = c.get("user").id;
      const { sort } = c.req.valid("query");
      const rows = await visibleBoards(db, viewerId)
        .select(boardColumns)
        .where("boards.owner_id", "=", viewerId)
        .$if(sort === "recent", (qb) =>
          qb.orderBy("boards.updated_at", "desc").orderBy("boards.id", "desc"),
        )
        .$if(sort === "custom", (qb) =>
          qb.orderBy(byteOrder("boards.position")).orderBy("boards.id"),
        )
        .execute();
      return c.json({ boards: rows.map(toBoard) }, 200);
    })
    .openapi(postBoardRoute, async (c) => {
      const viewerId = c.get("user").id;
      const { name, visibility } = c.req.valid("json");
      const id = await db.transaction().execute(async (trx) => {
        await lockBoardOrder(trx, viewerId);
        const first = await trx
          .selectFrom("boards")
          .select("position")
          .where("owner_id", "=", viewerId)
          .orderBy(byteOrder("position"))
          .limit(1)
          .executeTakeFirst();
        const board = await trx
          .insertInto("boards")
          .values({
            owner_id: viewerId,
            name,
            visibility,
            position: generateKeyBetween(null, first?.position ?? null),
          })
          .returning("id")
          .executeTakeFirstOrThrow();
        return board.id;
      });
      return c.json((await loadOwnBoard(db, viewerId, id)) as Board, 201);
    })
    .openapi(patchBoardRoute, async (c) => {
      const viewerId = c.get("user").id;
      const { id } = c.req.valid("param");
      const { name, visibility } = c.req.valid("json");
      const updated = await db
        .updateTable("boards")
        .set((eb) => ({
          name: name ?? eb.ref("name"),
          visibility: visibility ?? eb.ref("visibility"),
          shared_at:
            visibility === "friends"
              ? eb.fn.coalesce(
                  "shared_at",
                  eb
                    .case()
                    .when(
                      eb.exists(
                        eb
                          .selectFrom("board_items")
                          .select(eb.lit(1).as("one"))
                          .whereRef("board_items.board_id", "=", "boards.id"),
                      ),
                    )
                    .then(sql<Date>`now()`)
                    .end(),
                )
              : eb.ref("shared_at"),
        }))
        .where("id", "=", id)
        .where("owner_id", "=", viewerId)
        .returning("id")
        .executeTakeFirst();
      if (!updated) return c.json({ error: "not_found" as const }, 404);
      return c.json((await loadOwnBoard(db, viewerId, id)) as Board, 200);
    })
    .openapi(deleteBoardRoute, async (c) => {
      const viewerId = c.get("user").id;
      const { id } = c.req.valid("param");
      const deleted = await db
        .deleteFrom("boards")
        .where("id", "=", id)
        .where("owner_id", "=", viewerId)
        .returning("id")
        .executeTakeFirst();
      if (!deleted) return c.json({ error: "not_found" as const }, 404);
      return c.body(null, 204);
    })
    .openapi(putBoardPositionRoute, async (c) => {
      const viewerId = c.get("user").id;
      const { id } = c.req.valid("param");
      const { after } = c.req.valid("json");
      const result = await db.transaction().execute(async (trx) => {
        await lockBoardOrder(trx, viewerId);
        if (!(await lockOwnBoard(trx, viewerId, id))) return "not_found" as const;
        if (after === id) return "unknown_sibling" as const;
        const position = await keyAfterBoard(trx, viewerId, id, after);
        if (position === undefined) return "unknown_sibling" as const;
        await trx.updateTable("boards").set({ position }).where("id", "=", id).execute();
        return "ok" as const;
      });
      if (result === "not_found") return c.json({ error: result }, 404);
      if (result === "unknown_sibling") return c.json({ error: result }, 422);
      return c.body(null, 204);
    })
    .openapi(getBoardRoute, async (c) => {
      const viewerId = c.get("user").id;
      const { id } = c.req.valid("param");
      const { cursor, limit } = c.req.valid("query");
      const after = cursor === undefined ? null : decodeItemCursor(cursor);

      const board = await visibleBoards(db, viewerId)
        .innerJoin("profiles", "profiles.user_id", "boards.owner_id")
        .select((eb) => [
          ...boardColumns(eb),
          "profiles.user_id",
          "profiles.username",
          "profiles.name as owner_name",
          "profiles.photo_key",
        ])
        .where("boards.id", "=", id)
        .executeTakeFirst();
      if (!board) return c.json({ error: "not_found" as const }, 404);

      const rows = await visibleBoardItems(db, viewerId, id)
        .innerJoin("tags", "tags.id", "board_items.tag_id")
        .innerJoin("catalog_products as products", "products.id", "tags.product_id")
        .select((eb) => [
          "board_items.tag_id",
          "board_items.position",
          eb.ref("board_items.added_at").$castTo<Date>().as("added_at"),
          ...productCardColumns.map((column) => `products.${column}` as const),
        ])
        .$if(after !== null, (qb) => {
          const [position, tagId] = after as [string, string];
          return qb.where((eb) =>
            eb.or([
              eb(byteOrder("board_items.position"), ">", position),
              eb.and([
                eb("board_items.position", "=", position),
                eb("board_items.tag_id", ">", tagId),
              ]),
            ]),
          );
        })
        .orderBy(byteOrder("board_items.position"))
        .orderBy("board_items.tag_id")
        .limit(limit + 1)
        .execute();
      const page = rows.slice(0, limit);
      const last = page.at(-1);
      const isOwner = board.user_id === viewerId;
      const tagged = isOwner
        ? new Set(page.map((row) => row.id))
        : await taggedProductIds(
            db,
            viewerId,
            page.map((row) => row.id),
          );

      return c.json(
        {
          board: {
            ...toBoard(board),
            owner: {
              userId: board.user_id,
              username: board.username,
              name: board.owner_name,
              photoKey: board.photo_key,
            },
          },
          items: page.map((row) => ({
            tagId: row.tag_id,
            product: toProductCard(row, tagged.has(row.id)),
            addedAt: row.added_at.toISOString(),
          })),
          nextCursor:
            rows.length > limit && last ? encodeItemCursor(last.position, last.tag_id) : null,
        },
        200,
      );
    })
    .openapi(postBoardItemsRoute, async (c) => {
      const viewerId = c.get("user").id;
      const { id } = c.req.valid("param");
      const tagIds = [...new Set(c.req.valid("json").tagIds)];
      try {
        const result = await db.transaction().execute(async (trx) => {
          if (!(await lockOwnBoard(trx, viewerId, id))) return "not_found" as const;
          const owned = await ownTags(trx, viewerId)
            .select("tags.id")
            .where("tags.id", "in", tagIds)
            .execute();
          if (owned.length !== tagIds.length) return "unknown_tag" as const;
          return appendToBoards(trx, [id], tagIds);
        });
        if (result === "not_found") return c.json({ error: result }, 404);
        if (result === "unknown_tag") return c.json({ error: result }, 422);
        return c.json({ added: result }, 200);
      } catch (error) {
        if (error instanceof BoardFullError) return c.json({ error: "board_full" as const }, 422);
        throw error;
      }
    })
    .openapi(deleteBoardItemRoute, async (c) => {
      const viewerId = c.get("user").id;
      const { id, tagId } = c.req.valid("param");
      const removed = await db.transaction().execute(async (trx) => {
        if (!(await lockOwnBoard(trx, viewerId, id))) return false;
        const item = await trx
          .deleteFrom("board_items")
          .where("board_id", "=", id)
          .where("tag_id", "=", tagId)
          .returning("tag_id")
          .executeTakeFirst();
        if (!item) return false;
        await touchBoards(trx, [id]);
        return true;
      });
      if (!removed) return c.json({ error: "not_found" as const }, 404);
      return c.body(null, 204);
    })
    .openapi(putBoardItemPositionRoute, async (c) => {
      const viewerId = c.get("user").id;
      const { id, tagId } = c.req.valid("param");
      const { after } = c.req.valid("json");
      const result = await db.transaction().execute(async (trx) => {
        if (!(await lockOwnBoard(trx, viewerId, id))) return "not_found" as const;
        if (after === tagId) return "unknown_sibling" as const;
        const position = await keyAfterItem(trx, id, tagId, after);
        if (position === undefined) return "unknown_sibling" as const;
        const moved = await trx
          .updateTable("board_items")
          .set({ position })
          .where("board_id", "=", id)
          .where("tag_id", "=", tagId)
          .returning("tag_id")
          .executeTakeFirst();
        return moved ? ("ok" as const) : ("not_found" as const);
      });
      if (result === "not_found") return c.json({ error: result }, 404);
      if (result === "unknown_sibling") return c.json({ error: result }, 422);
      return c.body(null, 204);
    });
}
