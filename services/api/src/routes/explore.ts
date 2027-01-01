import { z } from "@hono/zod-openapi";
import type { Auth } from "../auth/auth.js";
import type { Db } from "../db.js";
import { createSnapshot, findSnapshot, loadViewer, servePage } from "../explore.js";
import { hideProduct, unhideProduct } from "../hidden-products.js";
import { recordViewed } from "../impressions.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import { rankingConfig } from "../ranking-config.js";
import type { FixedWindowLimiter } from "../rate-limit.js";
import {
  createRouter,
  defineRoute,
  NotFoundSchema,
  RateLimitedSchema,
  sessionResponses,
  sessionSecurity,
} from "./define-route.js";
import { ProductCardSchema } from "./product-card.js";
import { AlreadyTaggedSchema } from "./tags.js";

const DEFAULT_PAGE_SIZE = 24;
const MAX_PAGE_SIZE = 50;

/** Most viewed cards one `POST /v1/impressions` takes. */
export const IMPRESSION_BATCH_LIMIT = 100;

const cursorPattern = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\.\d{1,3}$/;

const ExplorePageSchema = z
  .object({
    requestId: z.uuid().openapi({
      description: "The ranking this page came from. Send it with `POST /v1/impressions`.",
    }),
    products: z.array(ProductCardSchema),
    nextCursor: z
      .string()
      .nullable()
      .openapi({ description: "Pass as `cursor` for the next page. Null on the last page." }),
  })
  .openapi("ExplorePage");

const FeedExpiredSchema = z.object({ error: z.literal("feed_expired") }).openapi("FeedExpired");

const ImpressionsSchema = z
  .object({
    requestId: z.uuid().openapi({ description: "`requestId` of the page the cards came from." }),
    productIds: z
      .array(z.uuid())
      .min(1)
      .max(IMPRESSION_BATCH_LIMIT)
      .openapi({ description: "Products whose cards were on screen. Repeats count once." }),
  })
  .openapi("Impressions");

const rateLimitedResponse = {
  429: {
    description: "Too many requests: wait `retryAfter` seconds.",
    content: { "application/json": { schema: RateLimitedSchema } },
  },
} as const;

const getExploreRoute = defineRoute({
  method: "get",
  path: "/explore",
  operationId: "getExplore",
  tags: ["explore"],
  summary: "The Explore feed",
  description: `One feed ranked for the viewer, up to ${rankingConfig.snapshot.size} products. Without \`cursor\` it ranks again, as on pull to refresh. With one it continues that ranking, which lasts ${rankingConfig.snapshot.lifetimeMinutes} minutes. Never has products the viewer tagged or hid, or that are unavailable. Rate-limited per user.`,
  security: sessionSecurity,
  request: {
    query: z.object({
      cursor: z
        .string()
        .regex(cursorPattern)
        .optional()
        .openapi({ description: "`nextCursor` from the previous page." }),
      limit: z.coerce.number().int().min(1).max(MAX_PAGE_SIZE).default(DEFAULT_PAGE_SIZE),
    }),
  },
  responses: {
    200: {
      description: "One page of the feed.",
      content: { "application/json": { schema: ExplorePageSchema } },
    },
    ...sessionResponses,
    410: {
      description: "The cursor's ranking has expired: start again without a cursor.",
      content: { "application/json": { schema: FeedExpiredSchema } },
    },
    ...rateLimitedResponse,
  },
});

const postImpressionsRoute = defineRoute({
  method: "post",
  path: "/impressions",
  operationId: "postImpressions",
  tags: ["explore"],
  summary: "Log viewed Explore cards",
  description:
    "Logs a batch of cards the viewer saw, once per card and `requestId`. Cards that weren't in that ranking, or whose ranking is gone, are ignored. Rate-limited per user.",
  security: sessionSecurity,
  request: {
    body: { required: true, content: { "application/json": { schema: ImpressionsSchema } } },
  },
  responses: {
    204: { description: "The batch is logged." },
    ...sessionResponses,
    ...rateLimitedResponse,
  },
});

const HiddenProductParamsSchema = z.object({
  productId: z.uuid().openapi({ param: { name: "productId", in: "path" } }),
});

const hideProductRoute = defineRoute({
  method: "put",
  path: "/explore/hidden/{productId}",
  operationId: "hideProduct",
  tags: ["explore"],
  summary: "Suggest less like this",
  description:
    "Hides the product from the viewer's Explore, an open feed included, and lowers their taste for its styles and brand, and less so its category. Repeating it changes nothing. Search still finds the product. Only the viewer knows.",
  security: sessionSecurity,
  request: { params: HiddenProductParamsSchema },
  responses: {
    204: { description: "The product is hidden." },
    ...sessionResponses,
    404: {
      description: "No product has this id.",
      content: { "application/json": { schema: NotFoundSchema } },
    },
    409: {
      description: "The viewer has tagged this product, so it isn't in their Explore.",
      content: { "application/json": { schema: AlreadyTaggedSchema } },
    },
  },
});

const unhideProductRoute = defineRoute({
  method: "delete",
  path: "/explore/hidden/{productId}",
  operationId: "unhideProduct",
  tags: ["explore"],
  summary: "Undo Suggest less like this",
  description:
    "Lets the product back into the viewer's Explore and gives back the taste that hiding it took. Does nothing when it isn't hidden.",
  security: sessionSecurity,
  request: { params: HiddenProductParamsSchema },
  responses: {
    204: { description: "The product isn't hidden." },
    ...sessionResponses,
  },
});

/** What the Explore routes are built from. */
export interface ExploreRoutesDeps {
  db: Db;
  auth: Auth;
  /** Limits feed pages, keyed by user id. */
  limiter: FixedWindowLimiter;
  /** Limits batches of viewed cards, keyed by user id. */
  impressionsLimiter: FixedWindowLimiter;
}

/**
 * Routes for `GET /v1/explore`, `PUT` and `DELETE /v1/explore/hidden/{productId}` and
 * `POST /v1/impressions` (Tech Spec §6.2). All need a session.
 *
 * @param deps - The database, the Better Auth instance and the rate limiters.
 * @returns A router to mount under `/v1`.
 */
export function exploreRoutes({ db, auth, limiter, impressionsLimiter }: ExploreRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/explore", requireSession(auth));
  router.use("/explore/*", requireSession(auth));
  router.use("/impressions", requireSession(auth));

  return router
    .openapi(getExploreRoute, async (c) => {
      const userId = c.get("user").id;
      const allowed = limiter.take(userId);
      if (!allowed.ok) {
        c.header("Retry-After", String(allowed.retryAfterSeconds));
        return c.json(
          { error: "rate_limited" as const, retryAfter: allowed.retryAfterSeconds },
          429,
        );
      }
      const { cursor, limit } = c.req.valid("query");
      const [snapshotId, offset] = cursor?.split(".") ?? [];
      const viewer = await loadViewer(db, userId);
      const snapshot = snapshotId
        ? await findSnapshot(db, userId, snapshotId)
        : await createSnapshot(db, viewer);
      if (!snapshot) return c.json({ error: "feed_expired" as const }, 410);
      const page = await servePage(db, viewer, snapshot, Number(offset ?? 0), limit);
      return c.json(
        {
          requestId: snapshot.id,
          products: page.products,
          nextCursor: page.nextOffset === null ? null : `${snapshot.id}.${page.nextOffset}`,
        },
        200,
      );
    })
    .openapi(postImpressionsRoute, async (c) => {
      const userId = c.get("user").id;
      const allowed = impressionsLimiter.take(userId);
      if (!allowed.ok) {
        c.header("Retry-After", String(allowed.retryAfterSeconds));
        return c.json(
          { error: "rate_limited" as const, retryAfter: allowed.retryAfterSeconds },
          429,
        );
      }
      const { requestId, productIds } = c.req.valid("json");
      await recordViewed(db, userId, requestId, productIds);
      return c.body(null, 204);
    })
    .openapi(hideProductRoute, async (c) => {
      const { productId } = c.req.valid("param");
      const result = await hideProduct(db, c.get("user").id, productId);
      if (result === "unknown_product") return c.json({ error: "not_found" as const }, 404);
      if (result !== "hidden") {
        return c.json({ error: "already_tagged" as const, tagId: result.taggedAs }, 409);
      }
      return c.body(null, 204);
    })
    .openapi(unhideProductRoute, async (c) => {
      const { productId } = c.req.valid("param");
      await db.transaction().execute((trx) => unhideProduct(trx, c.get("user").id, productId));
      return c.body(null, 204);
    });
}
