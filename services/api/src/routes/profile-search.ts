import { z } from "@hono/zod-openapi";
import type { Auth } from "../auth/auth.js";
import type { Db } from "../db.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import { findInProfile, PROFILE_SEARCH_LIMIT } from "../profile-search.js";
import type { FixedWindowLimiter } from "../rate-limit.js";
import { correctQuery } from "../search.js";
import type { CatalogWords } from "../spelling.js";
import { BoardSchema, loadOwnBoards } from "./boards.js";
import {
  createRouter,
  defineRoute,
  RateLimitedSchema,
  sessionResponses,
  sessionSecurity,
} from "./define-route.js";
import { loadTags, TagSchema } from "./tags.js";

const ProfileSearchResultsSchema = z
  .object({
    tags: z.array(TagSchema).openapi({
      description: `Matching Tags, newest first, at most ${PROFILE_SEARCH_LIMIT}.`,
    }),
    boards: z.array(BoardSchema).openapi({
      description: `Matching boards, most recently changed first, at most ${PROFILE_SEARCH_LIMIT}.`,
    }),
  })
  .openapi("ProfileSearchResults");

const profileSearchRoute = defineRoute({
  method: "get",
  path: "/me/search",
  operationId: "searchMyProfile",
  tags: ["search"],
  summary: "Search the viewer's boards and Tags",
  description:
    "The viewer's boards whose name, and Tags whose product title or brand, contain every word of `q`, ignoring case, accents and punctuation. When nothing does, misspelled words are corrected and searched again. Owner only. Rate-limited per user.",
  security: sessionSecurity,
  request: {
    query: z.object({
      q: z
        .string()
        .trim()
        .min(1)
        .max(100)
        .openapi({ description: "The search text.", example: "linen" }),
    }),
  },
  responses: {
    200: {
      description: "The matching Tags and boards.",
      content: { "application/json": { schema: ProfileSearchResultsSchema } },
    },
    ...sessionResponses,
    429: {
      description: "Too many searches: wait `retryAfter` seconds.",
      content: { "application/json": { schema: RateLimitedSchema } },
    },
  },
});

/** What the profile search route is built from. */
export interface ProfileSearchRoutesDeps {
  db: Db;
  auth: Auth;
  /** The catalog's words, for correcting misspelled searches. */
  words: CatalogWords;
  /** Limits profile searches, keyed by user id. */
  limiter: FixedWindowLimiter;
}

/**
 * The route for `GET /v1/me/search` (Tech Spec §5.3, §5.6). It needs a session.
 *
 * @param deps - The database, the Better Auth instance, the catalog's words and the rate limiter.
 * @returns A router to mount under `/v1`.
 */
export function profileSearchRoutes({ db, auth, words, limiter }: ProfileSearchRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/me/search", requireSession(auth));

  return router.openapi(profileSearchRoute, async (c) => {
    const viewerId = c.get("user").id;
    const limit = limiter.take(viewerId);
    if (!limit.ok) {
      c.header("Retry-After", String(limit.retryAfterSeconds));
      return c.json({ error: "rate_limited" as const, retryAfter: limit.retryAfterSeconds }, 429);
    }
    const { q } = c.req.valid("query");
    let found = await findInProfile(db, viewerId, q);
    if (found.tagIds.length === 0 && found.boardIds.length === 0) {
      const corrected = await correctQuery(db, words, q, "text");
      if (corrected) found = await findInProfile(db, viewerId, corrected);
    }
    const [tags, boards] = await Promise.all([
      loadTags(db, viewerId, found.tagIds),
      loadOwnBoards(db, viewerId, found.boardIds),
    ]);
    return c.json({ tags, boards }, 200);
  });
}
