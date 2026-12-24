import { createRoute, OpenAPIHono, type RouteConfig, z } from "@hono/zod-openapi";
import type { Env } from "hono";

/** Body of a `426 Upgrade Required` response. */
export const UpgradeRequiredSchema = z
  .object({
    error: z.literal("upgrade_required"),
    minVersion: z
      .string()
      .openapi({ description: "Lowest app version the API accepts.", example: "1.2.0" }),
  })
  .openapi("UpgradeRequired");

/** Body of a `400` response to a malformed `X-App-Version` header. */
export const InvalidAppVersionSchema = z
  .object({
    error: z.literal("invalid_app_version"),
  })
  .openapi("InvalidAppVersion");

/** Body of a `400` response to a request that fails its route's schema. */
export const InvalidRequestSchema = z
  .object({
    error: z.literal("invalid_request"),
    issues: z
      .array(
        z.object({
          path: z
            .string()
            .openapi({ description: "Dotted path to the invalid field.", example: "limit" }),
          message: z.string(),
        }),
      )
      .openapi({ description: "One entry per field that failed validation." }),
  })
  .openapi("InvalidRequest");

/** Body of a `401` response to a request without a valid session. */
export const UnauthorizedSchema = z
  .object({
    error: z.literal("unauthorized"),
  })
  .openapi("Unauthorized");

/** Body of a `429` response from a rate-limited route. */
export const RateLimitedSchema = z
  .object({
    error: z.literal("rate_limited"),
    retryAfter: z.number().int().openapi({ description: "Seconds until checks work again." }),
  })
  .openapi("RateLimited");

/** Body of a `404` response: nothing with this id, or nothing the viewer may see. */
export const NotFoundSchema = z.object({ error: z.literal("not_found") }).openapi("NotFound");

/** Name of the bearer security scheme in `openapi.yaml`. */
export const BEARER_AUTH = "bearerAuth";

/** Security requirement of a route that needs a session. */
export const sessionSecurity = [{ [BEARER_AUTH]: [] }];

/** The `401` response of a route that needs a session. Spread into its `responses`. */
export const sessionResponses = {
  401: {
    description: "No valid session: sign in again.",
    content: { "application/json": { schema: UnauthorizedSchema } },
  },
} as const;

/** Body of any `400` response, told apart by `error`. */
export const BadRequestSchema = z
  .discriminatedUnion("error", [InvalidAppVersionSchema, InvalidRequestSchema])
  .openapi("BadRequest");

const sharedResponses = {
  400: {
    description: "A malformed X-App-Version header, or a request that fails the route's schema.",
    content: { "application/json": { schema: BadRequestSchema } },
  },
  426: {
    description: "The app is older than the minimum supported version and must update.",
    content: { "application/json": { schema: UpgradeRequiredSchema } },
  },
} as const;

const sharedStatuses = Object.keys(sharedResponses);

/**
 * Defines a `/v1` route with the responses every route can return from shared
 * middleware and validation, so they always appear in `openapi.yaml`.
 *
 * @param config - The route's own OpenAPI config.
 * @returns The route config with the shared responses merged in.
 * @throws Error when the route declares its own `400` or `426`.
 */
export function defineRoute<const R extends RouteConfig>(config: R) {
  const redefined = Object.keys(config.responses).filter((status) =>
    sharedStatuses.includes(status),
  );
  if (redefined.length > 0) {
    throw new Error(
      `${config.method.toUpperCase()} ${config.path} redefines shared response ${redefined.join(", ")}`,
    );
  }
  return createRoute({
    ...config,
    responses: { ...sharedResponses, ...config.responses },
  });
}

/**
 * Creates a router whose request validation failures answer with the
 * documented `InvalidRequest` body. Register every route on one of these.
 *
 * @typeParam E - The Hono environment, such as `SessionEnv` for routes behind a session.
 * @returns An empty router.
 */
export function createRouter<E extends Env = Env>() {
  return new OpenAPIHono<E>({
    defaultHook: (result, c) => {
      if (!result.success) {
        const issues = result.error.issues.map((issue) => ({
          path: issue.path.map(String).join("."),
          message: issue.message,
        }));
        return c.json({ error: "invalid_request" as const, issues }, 400);
      }
    },
  });
}
