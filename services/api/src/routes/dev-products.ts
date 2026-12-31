import { z } from "@hono/zod-openapi";
import type { Auth } from "../auth/auth.js";
import type { Db } from "../db.js";
import { type OptionalSessionEnv, optionalSession } from "../middleware/session.js";
import { createRouter, defineRoute, sessionSecurity } from "./define-route.js";
import {
  ProductCardSchema,
  productCardColumns,
  taggedProductIds,
  toProductCard,
} from "./product-card.js";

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
    "Served only outside production. A session is optional and only sets `tagged` for the viewer. The real product endpoints replace it.",
  security: [...sessionSecurity, {}],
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
 * @param deps - The database to read products from and the Better Auth instance that reads the optional session.
 * @returns A router to mount under `/v1`.
 */
export function devProductRoutes({ db, auth }: { db: Db; auth: Auth }) {
  const router = createRouter<OptionalSessionEnv>();
  router.use("/dev/products", optionalSession(auth));
  return router.openapi(listDevProductsRoute, async (c) => {
    const rows = await db
      .selectFrom("catalog_products as products")
      .select(productCardColumns)
      .where("listed", "=", true)
      .orderBy("first_seen_at", "desc")
      .orderBy("id", "desc")
      .limit(limit)
      .execute();

    const tagged = await taggedProductIds(
      db,
      c.get("user")?.id,
      rows.map((row) => row.id),
    );
    return c.json({ products: rows.map((row) => toProductCard(row, tagged.has(row.id))) }, 200);
  });
}
