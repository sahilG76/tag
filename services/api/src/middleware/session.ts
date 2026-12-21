import type { MiddlewareHandler } from "hono";
import type { Auth } from "../auth/auth.js";

type SessionResult = NonNullable<Awaited<ReturnType<Auth["api"]["getSession"]>>>;

/** The signed-in user, as Better Auth stores it. */
export type SessionUser = SessionResult["user"];

/** Hono environment for routes behind {@link requireSession}. */
export interface SessionEnv {
  Variables: {
    user: SessionUser;
    session: SessionResult["session"];
  };
}

/**
 * Requires a session from a bearer token (iOS) or the session cookie (web), and gives handlers the
 * user as `c.get("user")` and the session as `c.get("session")`. When Better Auth extends the
 * session, the renewed session cookie is passed on in the response.
 *
 * @param auth - The Better Auth instance that issued the session.
 * @returns Middleware answering `401` with `{ error: "unauthorized" }` when there is no valid session.
 */
export function requireSession(auth: Auth): MiddlewareHandler<SessionEnv> {
  return async (c, next) => {
    const { headers, response: result } = await auth.api.getSession({
      headers: c.req.raw.headers,
      returnHeaders: true,
    });
    if (!result) return c.json({ error: "unauthorized" as const }, 401);
    c.set("user", result.user);
    c.set("session", result.session);
    await next();
    for (const cookie of headers.getSetCookie()) c.res.headers.append("set-cookie", cookie);
  };
}

/** Hono environment for routes behind {@link optionalSession}. */
export interface OptionalSessionEnv {
  Variables: {
    user: SessionUser | undefined;
  };
}

/**
 * Reads a session when the request carries one, for routes that also serve signed-out callers,
 * and gives handlers the user as `c.get("user")`, or undefined.
 *
 * @param auth - The Better Auth instance that issued the session.
 * @returns Middleware that never rejects a request.
 */
export function optionalSession(auth: Auth): MiddlewareHandler<OptionalSessionEnv> {
  return async (c, next) => {
    const result = await auth.api.getSession({ headers: c.req.raw.headers });
    c.set("user", result?.user);
    await next();
  };
}
