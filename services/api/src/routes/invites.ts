import { z } from "@hono/zod-openapi";
import type { Auth } from "../auth/auth.js";
import type { Db } from "../db.js";
import { findableProfile } from "../friends.js";
import { inviteCodeOf, inviterProfile } from "../invites.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import type { FixedWindowLimiter } from "../rate-limit.js";
import {
  createRouter,
  defineRoute,
  NotFoundSchema,
  RateLimitedSchema,
  sessionResponses,
  sessionSecurity,
} from "./define-route.js";
import { UserCardSchema } from "./user-card.js";

const UNKNOWN_CLIENT = "unknown";

const InviteSchema = z
  .object({
    code: z.string().openapi({
      description: "Your invite code. The link to share is `<web origin>/i/<code>`.",
      example: "h7Kq2mVx9RtB4nWcY8sLpD",
    }),
  })
  .openapi("Invite");

const InviterSchema = UserCardSchema.pick({ name: true, photoKey: true }).openapi("Inviter");

const InviteErrorSchema = z.object({ error: z.literal("profile_required") }).openapi("InviteError");

const postInviteRoute = defineRoute({
  method: "post",
  path: "/invites",
  operationId: "postInvite",
  tags: ["friends"],
  summary: "Get your invite code",
  description:
    "Makes your invite code the first time and returns the same one from then on. Anyone can use it, any number of times. Rate-limited per user.",
  security: sessionSecurity,
  responses: {
    200: {
      description: "Your code.",
      content: { "application/json": { schema: InviteSchema } },
    },
    ...sessionResponses,
    409: {
      description: "You haven't finished making your profile.",
      content: { "application/json": { schema: InviteErrorSchema } },
    },
    429: {
      description: "Too many calls: wait `retryAfter` seconds.",
      content: { "application/json": { schema: RateLimitedSchema } },
    },
  },
});

const getInviteRoute = defineRoute({
  method: "get",
  path: "/invites/{code}",
  operationId: "getInvite",
  tags: ["friends"],
  summary: "See who an invite is from",
  description:
    "The inviter's name and photo, nothing else. Public. Rate-limited per client address.",
  request: {
    params: z.object({
      code: z
        .string()
        .openapi({ param: { name: "code", in: "path" }, example: "h7Kq2mVx9RtB4nWcY8sLpD" }),
    }),
  },
  responses: {
    200: {
      description: "Who the invite is from.",
      content: { "application/json": { schema: InviterSchema } },
    },
    404: {
      description:
        "The code doesn't work. The same answer whether it never existed or its owner's account is gone.",
      content: { "application/json": { schema: NotFoundSchema } },
    },
    429: {
      description: "Too many lookups: wait `retryAfter` seconds.",
      content: { "application/json": { schema: RateLimitedSchema } },
    },
  },
});

/** What the invite routes are built from. */
export interface InviteRoutesDeps {
  db: Db;
  auth: Auth;
  /** Limits requests for your own code, keyed by user id. */
  limiter: FixedWindowLimiter;
  /** Limits public lookups, keyed by the client address Railway's edge sets in `X-Real-IP`. */
  lookupLimiter: FixedWindowLimiter;
}

/**
 * Routes for `POST /v1/invites`, which needs a session, and the public `GET /v1/invites/{code}`
 * (Tech Spec §5.3).
 *
 * @param deps - The database, the Better Auth instance and the two rate limiters.
 * @returns A router to mount under `/v1`.
 */
export function inviteRoutes({ db, auth, limiter, lookupLimiter }: InviteRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/invites", requireSession(auth));

  return router
    .openapi(postInviteRoute, async (c) => {
      const viewerId = c.get("user").id;
      const limit = limiter.take(viewerId);
      if (!limit.ok) {
        c.header("Retry-After", String(limit.retryAfterSeconds));
        return c.json({ error: "rate_limited" as const, retryAfter: limit.retryAfterSeconds }, 429);
      }

      const inviter = await db
        .selectFrom("profiles")
        .select("user_id")
        .where("user_id", "=", viewerId)
        .where(findableProfile())
        .executeTakeFirst();
      if (!inviter) return c.json({ error: "profile_required" as const }, 409);
      return c.json({ code: await inviteCodeOf(db, viewerId) }, 200);
    })
    .openapi(getInviteRoute, async (c) => {
      const limit = lookupLimiter.take(c.req.header("x-real-ip") ?? UNKNOWN_CLIENT);
      if (!limit.ok) {
        c.header("Retry-After", String(limit.retryAfterSeconds));
        return c.json({ error: "rate_limited" as const, retryAfter: limit.retryAfterSeconds }, 429);
      }

      const inviter = await inviterProfile(db, c.req.valid("param").code)
        .select(["profiles.name", "profiles.photo_key"])
        .executeTakeFirst();
      if (!inviter) return c.json({ error: "not_found" as const }, 404);
      return c.json({ name: inviter.name, photoKey: inviter.photo_key }, 200);
    });
}
