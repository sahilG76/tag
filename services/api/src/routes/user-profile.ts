import { z } from "@hono/zod-openapi";
import type { Auth } from "../auth/auth.js";
import { findProfileCard, visibleBoards } from "../authz.js";
import type { Db } from "../db.js";
import { connectionsTo, findableProfile } from "../friends.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import type { FixedWindowLimiter } from "../rate-limit.js";
import { isValidUsername, normalizeUsername } from "../usernames.js";
import { BoardSchema, boardColumns, toBoard } from "./boards.js";
import {
  createRouter,
  defineRoute,
  NotFoundSchema,
  RateLimitedSchema,
  sessionResponses,
  sessionSecurity,
} from "./define-route.js";
import { toUserCard, UserCardSchema } from "./user-card.js";

const UserProfileSchema = UserCardSchema.extend({
  connection: z.enum(["self", "none", "requested", "incoming", "friend"]).openapi({
    description:
      "How you stand to them: `self` (your own profile as friends see it), `none` (Add), `requested` (Requested, can cancel; also after a silent decline), `incoming` (they asked you: Accept or Decline), `friend`.",
  }),
  requestId: z.uuid().nullable().openapi({
    description: "The open request with `requested` or `incoming`, to cancel, accept or decline.",
  }),
  pronouns: z.string().nullable().openapi({
    description: "Display only. Null when not set, or when you aren't friends.",
    example: "she/her",
  }),
  boards: z.array(BoardSchema).openapi({
    description:
      "Their friends-visible boards, most recently changed first. Empty when you aren't friends.",
  }),
}).openapi("UserProfile");

const getUserProfileRoute = defineRoute({
  method: "get",
  path: "/users/{username}",
  operationId: "getUserProfile",
  tags: ["friends"],
  summary: "Open someone's profile",
  description:
    "A friend's pronouns and friends-visible boards. Anyone else shows only name, username, photo and where a friend request stands. Case and a leading `@` are ignored. Rate-limited per user.",
  security: sessionSecurity,
  request: {
    params: z.object({
      username: z
        .string()
        .max(64)
        .openapi({ param: { name: "username", in: "path" }, example: "maya" }),
    }),
  },
  responses: {
    200: {
      description: "The profile, as much of it as you may see.",
      content: { "application/json": { schema: UserProfileSchema } },
    },
    ...sessionResponses,
    404: {
      description: "Nobody with that username has finished making a profile.",
      content: { "application/json": { schema: NotFoundSchema } },
    },
    429: {
      description: "Too many profiles opened: wait `retryAfter` seconds.",
      content: { "application/json": { schema: RateLimitedSchema } },
    },
  },
});

/** What the user profile route is built from. */
export interface UserProfileRoutesDeps {
  db: Db;
  auth: Auth;
  /** Limits profiles opened, keyed by user id. */
  limiter: FixedWindowLimiter;
}

/**
 * Routes for `GET /v1/users/{username}` (Tech Spec §5.3, §5.4). Needs a session. Mount after
 * `userSearchRoutes`, whose `/users/search` this path would also match.
 *
 * @param deps - The database, the Better Auth instance and the rate limiter.
 * @returns A router to mount under `/v1`.
 */
export function userProfileRoutes({ db, auth, limiter }: UserProfileRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/users/:username", requireSession(auth));

  return router.openapi(getUserProfileRoute, async (c) => {
    const viewerId = c.get("user").id;
    const limit = limiter.take(viewerId);
    if (!limit.ok) {
      c.header("Retry-After", String(limit.retryAfterSeconds));
      return c.json({ error: "rate_limited" as const, retryAfter: limit.retryAfterSeconds }, 429);
    }

    const username = normalizeUsername(c.req.valid("param").username);
    const found = isValidUsername(username)
      ? await findProfileCard(db, viewerId, username)
      : undefined;
    if (!found) return c.json({ error: "not_found" as const }, 404);
    const { card, relation } = found;

    if (relation === "none") {
      const [findable, connections] = await Promise.all([
        db
          .selectFrom("profiles")
          .select("user_id")
          .where("user_id", "=", card.userId)
          .where(findableProfile())
          .executeTakeFirst(),
        connectionsTo(db, viewerId, [card.userId]),
      ]);
      if (!findable) return c.json({ error: "not_found" as const }, 404);
      const connection = connections.get(card.userId) ?? { status: "none" as const };
      return c.json(
        {
          ...toUserCard(card),
          connection: connection.status,
          requestId: "requestId" in connection ? connection.requestId : null,
          pronouns: null,
          boards: [],
        },
        200,
      );
    }

    const [profile, boards] = await Promise.all([
      db
        .selectFrom("profiles")
        .select("pronouns")
        .where("user_id", "=", card.userId)
        .executeTakeFirst(),
      visibleBoards(db, viewerId)
        .select(boardColumns)
        .where("boards.owner_id", "=", card.userId)
        .where("boards.visibility", "=", "friends")
        .orderBy("boards.updated_at", "desc")
        .orderBy("boards.id", "desc")
        .execute(),
    ]);
    return c.json(
      {
        ...toUserCard(card),
        connection: relation,
        requestId: null,
        pronouns: profile?.pronouns ?? null,
        boards: boards.map(toBoard),
      },
      200,
    );
  });
}
