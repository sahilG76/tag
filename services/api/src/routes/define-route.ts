import { createRoute, z, type RouteConfig } from "@hono/zod-openapi";

/** Body of a `426 Upgrade Required` response. */
export const UpgradeRequiredSchema = z
  .object({
    error: z.literal("upgrade_required"),
    minVersion: z.string().openapi({ description: "Lowest app version the API accepts.", example: "1.2.0" }),
  })
  .openapi("UpgradeRequired");

/** Body of a `400` response to an unparseable `X-App-Version` header. */
export const InvalidAppVersionSchema = z
  .object({
    error: z.literal("invalid_app_version"),
  })
  .openapi("InvalidAppVersion");

const appVersionResponses = {
  400: {
    description: "The X-App-Version header is not a version number.",
    content: { "application/json": { schema: InvalidAppVersionSchema } },
  },
  426: {
    description: "The app is older than the minimum supported version and must update.",
    content: { "application/json": { schema: UpgradeRequiredSchema } },
  },
} as const;

/**
 * Defines a `/v1` route with the responses every route can return from shared
 * middleware, so they always appear in `openapi.yaml`.
 *
 * @param config - The route's own OpenAPI config.
 * @returns The route config with the shared responses merged in.
 */
export function defineRoute<const R extends RouteConfig>(config: R) {
  return createRoute({
    ...config,
    responses: { ...appVersionResponses, ...config.responses },
  });
}
