import { z } from "@hono/zod-openapi";
import { sql } from "kysely";
import type { Auth } from "../auth/auth.js";
import { profileCardColumns, toProfileCard } from "../authz.js";
import type { Db } from "../db.js";
import { connectionsTo, findableProfile } from "../friends.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import type { FixedWindowLimiter } from "../rate-limit.js";
import { normalizeUsername, USERNAME_MAX } from "../usernames.js";
import {
  createRouter,
  defineRoute,
  RateLimitedSchema,
  sessionResponses,
  sessionSecurity,
} from "./define-route.js";
import { toUserCard, UserCardSchema } from "./user-card.js";

/** Most users one search returns. */
export const USER_SEARCH_LIMIT = 20;

const UserSearchResultSchema = UserCardSchema.extend({
  connection: z.enum(["none", "requested", "incoming", "friend"]).openapi({
    description:
      "What to show: `none` (Add), `requested` (Requested, can cancel; also after a silent decline), `incoming` (they asked you: Accept or Decline), `friend`.",
  }),
  requestId: z.uuid().nullable().openapi({
    description: "The open request with `requested` or `incoming`, to cancel, accept or decline.",
  }),
}).openapi("UserSearchResult");

const UserSearchSchema = z
  .object({
    users: z.array(UserSearchResultSchema).openapi({
      description: `Up to ${USER_SEARCH_LIMIT} people, an exact username first, then shortest usernames. Never you.`,
    }),
  })
  .openapi("UserSearch");

const searchUsersRoute = defineRoute({
  method: "get",
  path: "/users/search",
  operationId: "searchUsers",
  tags: ["friends"],
  summary: "Find people by username",
  description:
    "Matches usernames starting with `q`, ignoring case and a leading `@`. Only people who have finished making their profile appear. Rate-limited per user.",
  security: sessionSecurity,
  request: {
    query: z.object({
      q: z
        .string()
        .min(1)
        .max(64)
        .openapi({ param: { name: "q", in: "query" }, example: "may" }),
    }),
  },
  responses: {
    200: {
      description: "The matching people and how you stand to each.",
      content: { "application/json": { schema: UserSearchSchema } },
    },
    ...sessionResponses,
    429: {
      description: "Too many searches: wait `retryAfter` seconds.",
      content: { "application/json": { schema: RateLimitedSchema } },
    },
  },
});

const USERNAME_PREFIX = new RegExp(`^[a-z0-9._]{1,${USERNAME_MAX}}$`);

/** What the user search route is built from. */
export interface UserSearchRoutesDeps {
  db: Db;
  auth: Auth;
  /** Limits searches, keyed by user id. */
  limiter: FixedWindowLimiter;
}

/**
 * Routes for `GET /v1/users/search` (Tech Spec §5.3), used by Add friends. Needs a session.
 *
 * @param deps - The database, the Better Auth instance and the rate limiter.
 * @returns A router to mount under `/v1`.
 */
export function userSearchRoutes({ db, auth, limiter }: UserSearchRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/users/search", requireSession(auth));

  return router.openapi(searchUsersRoute, async (c) => {
    const viewerId = c.get("user").id;
    const limit = limiter.take(viewerId);
    if (!limit.ok) {
      c.header("Retry-After", String(limit.retryAfterSeconds));
      return c.json({ error: "rate_limited" as const, retryAfter: limit.retryAfterSeconds }, 429);
    }

    const prefix = normalizeUsername(c.req.valid("query").q);
    if (!USERNAME_PREFIX.test(prefix)) return c.json({ users: [] }, 200);

    const pattern = `${prefix.replace(/_/g, "\\_")}%`;
    const rows = await db
      .selectFrom("profiles")
      .select(profileCardColumns)
      .where(findableProfile())
      .where("profiles.user_id", "<>", viewerId)
      .where(sql<boolean>`profiles.username::text like ${pattern}`)
      .orderBy(sql`profiles.username::text = ${prefix}`, "desc")
      .orderBy(sql`length(profiles.username::text)`)
      .orderBy("profiles.username")
      .limit(USER_SEARCH_LIMIT)
      .execute();

    const connections = await connectionsTo(
      db,
      viewerId,
      rows.map((row) => row.user_id),
    );
    const users = rows.map((row) => {
      const connection = connections.get(row.user_id) ?? { status: "none" as const };
      return {
        ...toUserCard(toProfileCard(row)),
        connection: connection.status,
        requestId: "requestId" in connection ? connection.requestId : null,
      };
    });
    return c.json({ users }, 200);
  });
}
