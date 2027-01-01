import { z } from "@hono/zod-openapi";
import type { Auth } from "../auth/auth.js";
import { ownTags, visibleBoards } from "../authz.js";
import {
  appendToBoards,
  BOARD_TAG_LIMIT,
  BoardFullError,
  lockOwnBoards,
  lockTagAndBoards,
  RETRY,
  retryOnMove,
  touchBoards,
} from "../board-items.js";
import type { Db } from "../db.js";
import { unhideProduct } from "../hidden-products.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import { recordTasteEvent, tagEvent } from "../taste.js";
import {
  createRouter,
  defineRoute,
  NotFoundSchema,
  sessionResponses,
  sessionSecurity,
} from "./define-route.js";
import { ProductCardSchema, productCardColumns, toProductCard } from "./product-card.js";

const tagSources = ["explore", "search", "feed", "friend_board", "detail"] as const;

/** Most Tags one page of `GET /v1/me/tags` returns. */
export const TAGS_PAGE_LIMIT = 100;

const TagBoardSchema = z
  .object({
    id: z.uuid(),
    name: z.string().openapi({ example: "Summer linen" }),
  })
  .openapi("TagBoard");

/** A Tag as clients receive it. */
export const TagSchema = z
  .object({
    id: z.uuid(),
    product: ProductCardSchema,
    source: z.enum(tagSources).openapi({ description: "Where the product was tagged from." }),
    priceCentsAtSave: z
      .number()
      .int()
      .nullable()
      .openapi({ description: "The product's price when it was tagged.", example: 18800 }),
    createdAt: z.iso.datetime(),
    boards: z.array(TagBoardSchema).openapi({
      description:
        'The viewer\'s boards this Tag is on, by when it was added. A friends-visible board picked while the Tag is already on another one counts from when it was added to that one. Empty means "Not on a board".',
    }),
  })
  .openapi("Tag");

/** A Tag as clients receive it. */
export type Tag = z.infer<typeof TagSchema>;

const BoardIdsSchema = z
  .array(z.uuid())
  .max(50)
  .openapi({ description: "The viewer's boards to put the Tag on. Empty means Skip: Tags only." });

const PostTagSchema = z
  .object({
    productId: z.uuid(),
    boardIds: BoardIdsSchema,
    source: z.enum(tagSources),
    sourceRef: z.string().max(200).nullable().optional().openapi({
      description: "What the source was, such as the friend's board id for `friend_board`.",
    }),
  })
  .openapi("PostTag");

const PutTagBoardsSchema = z.object({ boardIds: BoardIdsSchema }).openapi("PutTagBoards");

const TagErrorSchema = z
  .object({
    error: z.enum(["unknown_product", "product_unavailable", "unknown_board", "board_full"]),
    boardId: z.uuid().optional().openapi({ description: "The board that is full." }),
  })
  .openapi("TagError");

/** The refusal when the viewer has a Tag of the product. */
export const AlreadyTaggedSchema = z
  .object({
    error: z.literal("already_tagged"),
    tagId: z.uuid().openapi({ description: "The viewer's Tag of this product." }),
  })
  .openapi("AlreadyTagged");

const TagIdParamsSchema = z.object({
  id: z.uuid().openapi({ param: { name: "id", in: "path" } }),
});

const tagWriteErrors = {
  422: {
    description: `A board isn't the viewer's (\`unknown_board\`), or would hold more than ${BOARD_TAG_LIMIT} Tags (\`board_full\`).`,
    content: { "application/json": { schema: TagErrorSchema } },
  },
} as const;

const postTagRoute = defineRoute({
  method: "post",
  path: "/tags",
  operationId: "postTag",
  tags: ["tags"],
  summary: "Tag a product from the save sheet",
  description: `Saves the product to the viewer's Tags and appends it to each picked board. With no boards it is Skip: saved privately to Tags only. The price at save is read from the product. One Tag per person per product. A product hidden from Explore no longer is.`,
  security: sessionSecurity,
  request: {
    body: { required: true, content: { "application/json": { schema: PostTagSchema } } },
  },
  responses: {
    201: {
      description: "The new Tag.",
      content: { "application/json": { schema: TagSchema } },
    },
    ...sessionResponses,
    409: {
      description: "The viewer already tagged this product: change its boards instead.",
      content: { "application/json": { schema: AlreadyTaggedSchema } },
    },
    422: {
      description: `No product has this id (\`unknown_product\`), the store stopped listing it (\`product_unavailable\`), a board isn't the viewer's (\`unknown_board\`), or a board would hold more than ${BOARD_TAG_LIMIT} Tags (\`board_full\`).`,
      content: { "application/json": { schema: TagErrorSchema } },
    },
  },
});

const putTagBoardsRoute = defineRoute({
  method: "put",
  path: "/tags/{id}/boards",
  operationId: "putTagBoards",
  tags: ["tags"],
  summary: "Change which boards a Tag is on",
  description:
    "Replaces the Tag's boards from the save sheet (Q3). Boards it joins get it at the end; boards it leaves keep their other Tags. An empty list leaves it in Tags only.",
  security: sessionSecurity,
  request: {
    params: TagIdParamsSchema,
    body: { required: true, content: { "application/json": { schema: PutTagBoardsSchema } } },
  },
  responses: {
    200: {
      description: "The Tag with its new boards.",
      content: { "application/json": { schema: TagSchema } },
    },
    ...sessionResponses,
    404: {
      description: "The viewer has no Tag with this id.",
      content: { "application/json": { schema: NotFoundSchema } },
    },
    ...tagWriteErrors,
  },
});

const deleteTagRoute = defineRoute({
  method: "delete",
  path: "/tags/{id}",
  operationId: "deleteTag",
  tags: ["tags"],
  summary: "Remove a Tag",
  description: "Removes it from Tags and from every board it is on.",
  security: sessionSecurity,
  request: { params: TagIdParamsSchema },
  responses: {
    204: { description: "The Tag is gone." },
    ...sessionResponses,
    404: {
      description: "The viewer has no Tag with this id.",
      content: { "application/json": { schema: NotFoundSchema } },
    },
  },
});

const TagsPageSchema = z
  .object({
    tags: z.array(TagSchema),
    nextCursor: z
      .string()
      .nullable()
      .openapi({ description: "Pass as `cursor` for the next page. Null on the last page." }),
  })
  .openapi("TagsPage");

const listMyTagsRoute = defineRoute({
  method: "get",
  path: "/me/tags",
  operationId: "listMyTags",
  tags: ["tags"],
  summary: "List the viewer's Tags",
  description: "Every Tag the viewer saved, newest first, with the boards each is on. Owner only.",
  security: sessionSecurity,
  request: {
    query: z.object({
      cursor: z.uuid().optional().openapi({ description: "`nextCursor` from the previous page." }),
      limit: z.coerce.number().int().min(1).max(TAGS_PAGE_LIMIT).default(50),
    }),
  },
  responses: {
    200: {
      description: "One page of Tags.",
      content: { "application/json": { schema: TagsPageSchema } },
    },
    ...sessionResponses,
  },
});

/**
 * Reads the viewer's Tags with their products and boards, in the order of `tagIds`.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @param tagIds - The viewer's Tags to read.
 * @returns The Tags that exist, as clients receive them.
 */
export async function loadTags(db: Db, viewerId: string, tagIds: string[]): Promise<Tag[]> {
  if (tagIds.length === 0) return [];
  const rows = await ownTags(db, viewerId)
    .innerJoin("catalog_products as products", "products.id", "tags.product_id")
    .select((eb) => [
      "tags.id as tag_id",
      "tags.source",
      "tags.price_cents_at_save",
      eb.ref("tags.created_at").$castTo<Date>().as("created_at"),
      ...productCardColumns.map((column) => `products.${column}` as const),
    ])
    .where("tags.id", "in", tagIds)
    .execute();
  const boards = await visibleBoards(db, viewerId)
    .innerJoin("board_items", "board_items.board_id", "boards.id")
    .select(["board_items.tag_id", "boards.id", "boards.name"])
    .where("boards.owner_id", "=", viewerId)
    .where("board_items.tag_id", "in", tagIds)
    .orderBy("board_items.added_at")
    .orderBy("boards.id")
    .execute();

  const byTag = new Map(rows.map((row) => [row.tag_id, row]));
  return tagIds.flatMap((tagId) => {
    const row = byTag.get(tagId);
    if (!row) return [];
    return [
      {
        id: row.tag_id,
        product: toProductCard(row, true),
        source: row.source,
        priceCentsAtSave: row.price_cents_at_save,
        createdAt: row.created_at.toISOString(),
        boards: boards
          .filter((board) => board.tag_id === tagId)
          .map((board) => ({ id: board.id, name: board.name })),
      },
    ];
  });
}

/** What the Tag routes are built from. */
export interface TagRoutesDeps {
  db: Db;
  auth: Auth;
}

/**
 * Routes for `POST /v1/tags`, `PUT /v1/tags/{id}/boards`, `DELETE /v1/tags/{id}` and
 * `GET /v1/me/tags` (Tech Spec §5.3). All need a session.
 *
 * @param deps - The database and the Better Auth instance.
 * @returns A router to mount under `/v1`.
 */
export function tagRoutes({ db, auth }: TagRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/tags", requireSession(auth));
  router.use("/tags/*", requireSession(auth));
  router.use("/me/tags", requireSession(auth));

  return router
    .openapi(postTagRoute, async (c) => {
      const viewerId = c.get("user").id;
      const body = c.req.valid("json");
      const boardIds = [...new Set(body.boardIds)];

      const product = await db
        .selectFrom("catalog_products as products")
        .select(["id", "availability", "price_cents"])
        .where("id", "=", body.productId)
        .executeTakeFirst();
      if (!product) return c.json({ error: "unknown_product" as const }, 422);
      if (product.availability !== "available") {
        return c.json({ error: "product_unavailable" as const }, 422);
      }

      try {
        const result = await db.transaction().execute(async (trx) => {
          const owned = await lockOwnBoards(trx, viewerId, boardIds);
          if (owned.length !== boardIds.length) return { error: "unknown_board" as const };
          const tag = await trx
            .insertInto("tags")
            .values({
              user_id: viewerId,
              product_id: product.id,
              source: body.source,
              source_ref: body.sourceRef ?? null,
              price_cents_at_save: product.price_cents,
            })
            .onConflict((oc) => oc.columns(["user_id", "product_id"]).doNothing())
            .returning("id")
            .executeTakeFirst();
          if (!tag) return { error: "already_tagged" as const };
          await appendToBoards(trx, owned, [tag.id]);
          await unhideProduct(trx, viewerId, product.id);
          await recordTasteEvent(trx, viewerId, product.id, tagEvent(body.source, owned.length));
          return { tagId: tag.id };
        });
        if ("tagId" in result) {
          const [tag] = await loadTags(db, viewerId, [result.tagId]);
          return c.json(tag as Tag, 201);
        }
        if (result.error === "already_tagged") {
          const existing = await ownTags(db, viewerId)
            .select("tags.id")
            .where("tags.product_id", "=", product.id)
            .executeTakeFirstOrThrow();
          return c.json({ error: result.error, tagId: existing.id }, 409);
        }
        return c.json({ error: result.error }, 422);
      } catch (error) {
        if (error instanceof BoardFullError) {
          return c.json({ error: "board_full" as const, boardId: error.boardId }, 422);
        }
        throw error;
      }
    })
    .openapi(putTagBoardsRoute, async (c) => {
      const viewerId = c.get("user").id;
      const { id } = c.req.valid("param");
      const boardIds = [...new Set(c.req.valid("json").boardIds)];

      try {
        const result = await retryOnMove(db, async (trx) => {
          const lock = await lockTagAndBoards(trx, viewerId, id, boardIds, "no key update");
          if (lock === "not_found" || lock === RETRY) return lock;
          if (boardIds.some((boardId) => !lock.locked.includes(boardId))) {
            return "unknown_board" as const;
          }

          await appendToBoards(trx, boardIds, [id]);
          const leaving = lock.current.filter((boardId) => !boardIds.includes(boardId));
          if (leaving.length > 0) {
            await trx
              .deleteFrom("board_items")
              .where("tag_id", "=", id)
              .where("board_id", "in", leaving)
              .execute();
            await touchBoards(trx, leaving);
          }
          return "ok" as const;
        });
        if (result === "not_found") return c.json({ error: result }, 404);
        if (result === "unknown_board") return c.json({ error: result }, 422);
        const [tag] = await loadTags(db, viewerId, [id]);
        return c.json(tag as Tag, 200);
      } catch (error) {
        if (error instanceof BoardFullError) {
          return c.json({ error: "board_full" as const, boardId: error.boardId }, 422);
        }
        throw error;
      }
    })
    .openapi(deleteTagRoute, async (c) => {
      const viewerId = c.get("user").id;
      const { id } = c.req.valid("param");
      const deleted = await retryOnMove(db, async (trx) => {
        const lock = await lockTagAndBoards(trx, viewerId, id, [], "update");
        if (lock === "not_found") return false;
        if (lock === RETRY) return lock;
        await trx.deleteFrom("board_items").where("tag_id", "=", id).execute();
        await touchBoards(trx, lock.current);
        const { product_id } = await trx
          .deleteFrom("tags")
          .where("id", "=", id)
          .returning("product_id")
          .executeTakeFirstOrThrow();
        await recordTasteEvent(trx, viewerId, product_id, "untag");
        return true;
      });
      if (!deleted) return c.json({ error: "not_found" as const }, 404);
      return c.body(null, 204);
    })
    .openapi(listMyTagsRoute, async (c) => {
      const viewerId = c.get("user").id;
      const { cursor, limit } = c.req.valid("query");
      let page = ownTags(db, viewerId)
        .select("tags.id")
        .orderBy("tags.id", "desc")
        .limit(limit + 1);
      if (cursor) page = page.where("tags.id", "<", cursor);
      const ids = (await page.execute()).map((row) => row.id);
      const pageIds = ids.slice(0, limit);
      const tags = await loadTags(db, viewerId, pageIds);
      return c.json(
        { tags, nextCursor: ids.length > limit ? (pageIds.at(-1) ?? null) : null },
        200,
      );
    });
}
