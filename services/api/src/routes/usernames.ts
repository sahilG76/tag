import { z } from "@hono/zod-openapi";
import type { Auth } from "../auth/auth.js";
import type { Db } from "../db.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import type { FixedWindowLimiter } from "../rate-limit.js";
import { isValidUsername, normalizeUsername, suggestUsernames } from "../usernames.js";
import { createRouter, defineRoute, sessionResponses, sessionSecurity } from "./define-route.js";

const UsernameAvailabilitySchema = z
  .object({
    username: z
      .string()
      .openapi({ description: "The username as checked: trimmed and lowercased." }),
    available: z.boolean(),
    reason: z.enum(["invalid", "taken"]).nullable().openapi({
      description:
        "Why it isn't available: `invalid` breaks the 3–20 `a–z 0–9 . _` rule, `taken` belongs to someone else. Null when available.",
    }),
    suggestions: z.array(z.string()).openapi({
      description: "Up to 3 free usernames when this one isn't available; empty otherwise.",
    }),
  })
  .openapi("UsernameAvailability");

/** Body of a `429` response from a rate-limited route. */
export const RateLimitedSchema = z
  .object({
    error: z.literal("rate_limited"),
    retryAfter: z.number().int().openapi({ description: "Seconds until checks work again." }),
  })
  .openapi("RateLimited");

const getUsernameAvailabilityRoute = defineRoute({
  method: "get",
  path: "/usernames/{username}/available",
  operationId: "getUsernameAvailability",
  tags: ["me"],
  summary: "Check whether a username is free",
  description:
    "The live check on Make your profile. Your own username counts as available. Rate-limited per user.",
  security: sessionSecurity,
  request: {
    params: z.object({
      username: z
        .string()
        .max(64)
        .openapi({ param: { name: "username", in: "path" }, example: "alex" }),
    }),
  },
  responses: {
    200: {
      description: "Whether the username is free, with suggestions when it isn't.",
      content: { "application/json": { schema: UsernameAvailabilitySchema } },
    },
    ...sessionResponses,
    429: {
      description: "Too many checks: wait `retryAfter` seconds.",
      content: { "application/json": { schema: RateLimitedSchema } },
    },
  },
});

/** What the username routes are built from. */
export interface UsernameRoutesDeps {
  db: Db;
  auth: Auth;
  /** Limits availability checks, keyed by user id. */
  limiter: FixedWindowLimiter;
}

/**
 * Routes for `GET /v1/usernames/{username}/available`. Needs a session.
 *
 * @param deps - The database, the Better Auth instance and the rate limiter.
 * @returns A router to mount under `/v1`.
 */
export function usernameRoutes({ db, auth, limiter }: UsernameRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/usernames/*", requireSession(auth));

  return router.openapi(getUsernameAvailabilityRoute, async (c) => {
    const user = c.get("user");
    const limit = limiter.take(user.id);
    if (!limit.ok) {
      c.header("Retry-After", String(limit.retryAfterSeconds));
      return c.json({ error: "rate_limited" as const, retryAfter: limit.retryAfterSeconds }, 429);
    }

    const username = normalizeUsername(c.req.valid("param").username);
    if (!isValidUsername(username)) {
      const suggestions = await suggestUsernames(db, username, user.name);
      return c.json({ username, available: false, reason: "invalid" as const, suggestions }, 200);
    }

    const owner = await db
      .selectFrom("profiles")
      .select("user_id")
      .where("username", "=", username)
      .executeTakeFirst();
    if (owner && owner.user_id !== user.id) {
      const suggestions = await suggestUsernames(db, username, user.name);
      return c.json({ username, available: false, reason: "taken" as const, suggestions }, 200);
    }
    return c.json({ username, available: true, reason: null, suggestions: [] }, 200);
  });
}
