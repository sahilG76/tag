import { z } from "@hono/zod-openapi";
import type { Db } from "../db.js";
import { createRouter, defineRoute } from "./define-route.js";
import { ProductCardSchema, productCardColumns, toProductCard } from "./product-card.js";

const DevProductsSchema = z
  .object({
    products: z.array(ProductCardSchema),
  })
  .openapi("DevProducts");

const listDevProductsRoute = defineRoute({
  method: "get",
  path: "/dev/products",
  operationId: "listDevProducts",
  tags: ["dev"],
  summary: "List seed products for the developer-only Explore screen",
  description:
    "Served only outside production, without a session. The real product endpoints replace it.",
  responses: {
    200: {
      description: "Listed products, newest first, at most 100.",
      content: { "application/json": { schema: DevProductsSchema } },
    },
  },
});

const limit = 100;

/**
 * Routes for `GET /v1/dev/products`. Mount only outside production, or in production with `DEV_ROUTES_IN_PRODUCTION=1`; see {@link devRoutesEnabled}.
 *
 * @param db - The database to read products from.
 * @returns A router to mount under `/v1`.
 */
export function devProductRoutes(db: Db) {
  return createRouter().openapi(listDevProductsRoute, async (c) => {
    const rows = await db
      .selectFrom("products")
      .select(productCardColumns)
      .where("listed", "=", true)
      .orderBy("first_seen_at", "desc")
      .orderBy("id", "desc")
      .limit(limit)
      .execute();

    return c.json({ products: rows.map(toProductCard) }, 200);
  });
}
