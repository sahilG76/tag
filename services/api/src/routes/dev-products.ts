import { z } from "@hono/zod-openapi";
import type { Db } from "../db.js";
import { createRouter, defineRoute } from "./define-route.js";

const DevProductImageSchema = z
  .object({
    key: z.string().openapi({ description: "The image's key on the CDN." }),
    width: z.number().int().openapi({ description: "Width in pixels.", example: 1080 }),
    height: z.number().int().openapi({ description: "Height in pixels.", example: 1350 }),
    blurhash: z
      .string()
      .nullable()
      .openapi({ description: "Placeholder shown while the image loads." }),
  })
  .openapi("DevProductImage");

const DevProductCardSchema = z
  .object({
    id: z.uuid(),
    title: z.string(),
    brand: z.string().nullable(),
    store: z.string().openapi({ description: "The store's display name." }),
    priceCents: z
      .number()
      .int()
      .nullable()
      .openapi({ description: "Price in the currency's minor unit.", example: 18800 }),
    currency: z.string().openapi({ description: "ISO 4217 code.", example: "USD" }),
    image: DevProductImageSchema.nullable().openapi({
      description: "The main photo, or null before images are copied.",
    }),
    tagged: z.boolean().openapi({
      description: "Whether the viewer has tagged it. Always false: this route has no viewer.",
    }),
    available: z.boolean().openapi({ description: "False once the store stops listing it." }),
  })
  .openapi("DevProductCard");

const DevProductsSchema = z
  .object({
    products: z.array(DevProductCardSchema),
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
 * Routes for `GET /v1/dev/products`. Mount only outside production; see {@link devRoutesEnabled}.
 *
 * @param db - The database to read products from.
 * @returns A router to mount under `/v1`.
 */
export function devProductRoutes(db: Db) {
  return createRouter().openapi(listDevProductsRoute, async (c) => {
    const rows = await db
      .selectFrom("products")
      .select([
        "id",
        "title",
        "brand",
        "store_name",
        "price_cents",
        "currency",
        "availability",
        "image_key",
        "image_w",
        "image_h",
        "blurhash",
      ])
      .where("listed", "=", true)
      .orderBy("first_seen_at", "desc")
      .orderBy("id", "desc")
      .limit(limit)
      .execute();

    const products = rows.map((row) => ({
      id: row.id,
      title: row.title,
      brand: row.brand,
      store: row.store_name,
      priceCents: row.price_cents,
      currency: row.currency,
      image:
        row.image_key && row.image_w && row.image_h
          ? { key: row.image_key, width: row.image_w, height: row.image_h, blurhash: row.blurhash }
          : null,
      tagged: false,
      available: row.availability === "available",
    }));
    return c.json({ products }, 200);
  });
}
