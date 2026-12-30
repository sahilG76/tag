import { z } from "@hono/zod-openapi";
import { type Selectable, sql } from "kysely";
import { ownTags } from "../authz.js";
import type { Db } from "../db.js";
import type { Products } from "../schema.js";

/** A product's main photo on the CDN, with its size and placeholder. */
export const ProductImageSchema = z
  .object({
    key: z.string().openapi({ description: "The image's key on the CDN." }),
    width: z.number().int().openapi({ description: "Width in pixels.", example: 1080 }),
    height: z.number().int().openapi({ description: "Height in pixels.", example: 1350 }),
    blurhash: z
      .string()
      .nullable()
      .openapi({ description: "Placeholder shown while the image loads." }),
  })
  .openapi("ProductImage");

/** The product card every product list renders, per Tech Spec §5.1. */
export const ProductCardSchema = z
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
    image: ProductImageSchema.nullable().openapi({
      description: "The main photo, or null before images are copied.",
    }),
    tagged: z.boolean().openapi({
      description: "Whether the viewer has tagged it. False when signed out.",
    }),
    available: z.boolean().openapi({ description: "False once the store stops listing it." }),
  })
  .openapi("ProductCard");

/** A product card as clients receive it. */
export type ProductCard = z.infer<typeof ProductCardSchema>;

/** The `products` columns a card is built from. */
export const productCardColumns = [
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
] as const;

type ProductCardRow = Pick<Selectable<Products>, (typeof productCardColumns)[number]>;

/**
 * Whether search and Explore may show a `products` row: listed, available and with its main photo
 * ready.
 *
 * @returns The condition, for a query that selects from `products`.
 */
export function isShowable() {
  return sql<boolean>`(
    products.listed and products.availability = 'available'
    and products.image_key is not null and products.image_w is not null and products.image_h is not null
  )`;
}

/**
 * Builds a product card from a `products` row.
 *
 * @param row - The row, with at least {@link productCardColumns}.
 * @param tagged - Whether the viewer has tagged the product.
 * @returns The card.
 */
export function toProductCard(row: ProductCardRow, tagged: boolean): ProductCard {
  return {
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
    tagged,
    available: row.availability === "available",
  };
}

/**
 * Finds which of some products the viewer has tagged, for the cards' `tagged` field.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user, or undefined when signed out.
 * @param productIds - The products on the page.
 * @returns The ids of the products the viewer has tagged.
 */
export async function taggedProductIds(
  db: Db,
  viewerId: string | undefined,
  productIds: string[],
): Promise<Set<string>> {
  if (!viewerId || productIds.length === 0) return new Set();
  const rows = await ownTags(db, viewerId)
    .select("tags.product_id")
    .where("tags.product_id", "in", productIds)
    .execute();
  return new Set(rows.map((row) => row.product_id));
}
