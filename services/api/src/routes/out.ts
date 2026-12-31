import { z } from "@hono/zod-openapi";
import type { Auth } from "../auth/auth.js";
import type { Db } from "../db.js";
import type { Clicks } from "../schema.js";
import { createRouter, defineRoute } from "./define-route.js";

type Surface = Clicks["surface"];

const surfaces = [
  "detail",
  "explore",
  "search",
  "feed",
  "friend_board",
  "unknown",
] as const satisfies readonly Surface[];

const OutNotFoundSchema = z.object({ error: z.literal("not_found") }).openapi("OutNotFound");

const getOutRoute = defineRoute({
  method: "get",
  path: "/out/{productId}",
  operationId: "getOut",
  tags: ["signals"],
  summary: "Open a product's store page",
  description:
    "The View at [store] link. Logs a click, with the user when a session is present, then redirects to the product's store page. Public.",
  request: {
    params: z.object({
      productId: z.uuid().openapi({ param: { name: "productId", in: "path" } }),
    }),
    query: z.object({
      s: z
        .string()
        .optional()
        .openapi({
          description: `Where the link was tapped: ${surfaces.join(", ")}. Missing or other values log \`unknown\`.`,
          example: "detail",
        }),
    }),
  },
  responses: {
    302: {
      description: "Redirect to the product's store page.",
      headers: z.object({
        Location: z.url().openapi({ description: "The product's https store URL." }),
      }),
    },
    404: {
      description: "No product has this id, its brand is hidden, or its store URL is not https.",
      content: { "application/json": { schema: OutNotFoundSchema } },
    },
  },
});

function toSurface(value: string | undefined): Surface {
  return surfaces.find((surface) => surface === value) ?? "unknown";
}

function errorSummary(error: unknown) {
  if (!(error instanceof Error)) return { name: typeof error };
  return { name: error.name, code: "code" in error ? error.code : undefined };
}

function httpsUrl(value: string): string | null {
  if (!URL.canParse(value)) return null;
  const url = new URL(value);
  return url.protocol === "https:" ? url.href : null;
}

/**
 * Routes for `GET /v1/out/{productId}`, the public View at [store] redirect that logs to `clicks`.
 *
 * @param deps - The database to read products from and write clicks to, and sign-in to find the optional session.
 * @returns A router to mount under `/v1`.
 */
export function outRoutes({ db, auth }: { db: Db; auth: Auth }) {
  return createRouter().openapi(getOutRoute, async (c) => {
    const { productId } = c.req.valid("param");
    const surface = toSurface(c.req.valid("query").s);
    const product = await db
      .selectFrom("catalog_products as products")
      .select("url")
      .where("id", "=", productId)
      .executeTakeFirst();
    const location = product?.url ? httpsUrl(product.url) : null;
    if (!location) return c.json({ error: "not_found" as const }, 404);

    try {
      const session = await auth.api.getSession({ headers: c.req.raw.headers });
      await db
        .insertInto("clicks")
        .values({ user_id: session?.user.id ?? null, product_id: productId, surface })
        .execute();
    } catch (error) {
      console.error("out click not logged", { productId, surface, ...errorSummary(error) });
    }
    return c.redirect(location, 302);
  });
}
