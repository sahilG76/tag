import { z } from "@hono/zod-openapi";
import { symmetricEncrypt } from "better-auth/crypto";
import {
  AppleTokenError,
  type AppleTokens,
  exchangeAppleAuthorizationCode,
} from "../auth/apple.js";
import type { AppleConfig, Auth } from "../auth/auth.js";
import type { Db } from "../db.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import { createRouter, defineRoute, sessionResponses, sessionSecurity } from "./define-route.js";

const MeSchema = z
  .object({
    id: z.uuid().openapi({ description: "The signed-in user's id." }),
  })
  .openapi("Me");

const getMeRoute = defineRoute({
  method: "get",
  path: "/me",
  operationId: "getMe",
  tags: ["me"],
  summary: "Get the signed-in user",
  security: sessionSecurity,
  responses: {
    200: {
      description: "The signed-in user.",
      content: { "application/json": { schema: MeSchema } },
    },
    ...sessionResponses,
  },
});

const AppleAuthorizationSchema = z
  .object({
    authorizationCode: z.string().min(1).openapi({
      description:
        "The one-time code from `ASAuthorizationAppleIDCredential.authorizationCode`, as UTF-8 text.",
    }),
  })
  .openapi("AppleAuthorization");

const AppleAuthorizationErrorSchema = z
  .object({
    error: z.enum([
      "no_apple_account",
      "invalid_authorization_code",
      "apple_account_mismatch",
      "apple_unavailable",
    ]),
  })
  .openapi("AppleAuthorizationError");

const postAppleAuthorizationRoute = defineRoute({
  method: "post",
  path: "/me/apple-authorization",
  operationId: "postAppleAuthorization",
  tags: ["me"],
  summary: "Store Apple's refresh token after Sign in with Apple",
  description:
    "Call right after signing in with Apple on iOS. The API exchanges the authorization code for Apple's refresh token and keeps it, encrypted, to revoke it when the account is deleted.",
  security: sessionSecurity,
  request: {
    body: { required: true, content: { "application/json": { schema: AppleAuthorizationSchema } } },
  },
  responses: {
    204: { description: "The refresh token is stored." },
    ...sessionResponses,
    409: {
      description: "The user didn't sign in with Apple.",
      content: { "application/json": { schema: AppleAuthorizationErrorSchema } },
    },
    422: {
      description:
        "Apple refused the code (it expired, was used already, or is for another app), or the code belongs to a different Apple account than the signed-in user's.",
      content: { "application/json": { schema: AppleAuthorizationErrorSchema } },
    },
    503: {
      description:
        "Sign in with Apple isn't configured, Apple refused our credentials, or Apple didn't answer in time.",
      content: { "application/json": { schema: AppleAuthorizationErrorSchema } },
    },
  },
});

/** What the `/me` routes are built from. */
export interface MeRoutesDeps {
  db: Db;
  auth: Auth;
  apple: AppleConfig;
}

/**
 * Routes for `GET /v1/me` and `POST /v1/me/apple-authorization`. Both need a session.
 *
 * @param deps - The database, the Better Auth instance and the Apple settings.
 * @returns A router to mount under `/v1`.
 */
export function meRoutes({ db, auth, apple }: MeRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/me", requireSession(auth));
  router.use("/me/*", requireSession(auth));

  return router
    .openapi(getMeRoute, (c) => c.json({ id: c.get("user").id }, 200))
    .openapi(postAppleAuthorizationRoute, async (c) => {
      const userId = c.get("user").id;
      const account = await db
        .selectFrom("account")
        .select(["id", "accountId"])
        .where("userId", "=", userId)
        .where("providerId", "=", "apple")
        .executeTakeFirst();
      if (!account) return c.json({ error: "no_apple_account" as const }, 409);
      if (!apple.bundleId || !apple.signingKey) {
        return c.json({ error: "apple_unavailable" as const }, 503);
      }

      let tokens: AppleTokens;
      try {
        tokens = await exchangeAppleAuthorizationCode(
          apple.signingKey,
          apple.bundleId,
          c.req.valid("json").authorizationCode,
        );
      } catch (error) {
        if (error instanceof AppleTokenError && error.code === "invalid_grant") {
          return c.json({ error: "invalid_authorization_code" as const }, 422);
        }
        console.error(
          "apple authorization code exchange failed",
          error instanceof AppleTokenError
            ? { status: error.status, code: error.code }
            : { name: error instanceof Error ? error.name : typeof error },
        );
        return c.json({ error: "apple_unavailable" as const }, 503);
      }

      if (tokens.subject !== account.accountId) {
        return c.json({ error: "apple_account_mismatch" as const }, 422);
      }

      const context = await auth.$context;
      await db
        .updateTable("account")
        .set({
          refreshToken: await symmetricEncrypt({
            key: context.secretConfig,
            data: tokens.refreshToken,
          }),
          updatedAt: new Date(),
        })
        .where("id", "=", account.id)
        .execute();
      return c.body(null, 204);
    });
}
