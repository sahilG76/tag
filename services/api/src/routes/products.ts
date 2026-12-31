import { z } from "@hono/zod-openapi";
import type { Auth } from "../auth/auth.js";
import type { Db } from "../db.js";
import { type OptionalSessionEnv, optionalSession } from "../middleware/session.js";
import { type RefreshProduct, refreshIfStale } from "../product-refresh.js";
import { createRouter, defineRoute, NotFoundSchema, sessionSecurity } from "./define-route.js";
import {
  ProductCardSchema,
  productCardColumns,
  taggedProductIds,
  toProductCard,
} from "./product-card.js";

const ProductExtraImageSchema = z
  .object({
    key: z.string().openapi({ description: "The image's key on the CDN." }),
    width: z.number().int().openapi({ description: "Width in pixels.", example: 1080 }),
    height: z.number().int().openapi({ description: "Height in pixels.", example: 1350 }),
  })
  .openapi("ProductExtraImage");

const StyleLabelSchema = z
  .object({
    id: z.uuid(),
    name: z.string().openapi({ example: "Minimal" }),
  })
  .openapi("StyleLabel");

const ProductDetailSchema = ProductCardSchema.extend({
  extraImages: z
    .array(ProductExtraImageSchema)
    .openapi({ description: "Photos after the main one, in the store's order." }),
  department: z
    .array(z.string())
    .openapi({ description: "Departments the product is sold in.", example: ["men", "women"] }),
  fitNote: z
    .string()
    .nullable()
    .openapi({ description: "A short note on fit, at most 60 characters." }),
  outPath: z.string().openapi({
    description: "Path of the View at [store] link, relative to the API origin.",
    example: "/v1/out/01900000-0000-7000-8000-00000000e001?s=detail",
  }),
  hasStoreLink: z.boolean().openapi({
    description: "False when the store must not be linked, so `outPath` answers 404.",
  }),
  styleLabel: StyleLabelSchema.nullable().openapi({
    description:
      "The product's highest-weight visible style label. Null unless the viewer has tagged it.",
  }),
}).openapi("ProductDetail");

const getProductRoute = defineRoute({
  method: "get",
  path: "/products/{id}",
  operationId: "getProduct",
  tags: ["products"],
  summary: "Get a product for Tag detail",
  description:
    "Unlisted products stay readable, so existing Tags keep working. A product of a hidden brand is unavailable, with no photos and no store link. With a session, `tagged` and `styleLabel` are for the viewer; without one, both are empty. A Shopify product not refreshed in the last hour is refreshed from its store first, waiting at most 1.5 s; past that the stored data is returned and the refresh finishes in the background. Served only outside production until the signed-in product endpoints replace it.",
  security: [...sessionSecurity, {}],
  request: {
    params: z.object({
      id: z.uuid().openapi({ param: { name: "id", in: "path" } }),
    }),
  },
  responses: {
    200: {
      description: "The product.",
      content: { "application/json": { schema: ProductDetailSchema } },
    },
    404: {
      description: "No product has this id.",
      content: { "application/json": { schema: NotFoundSchema } },
    },
  },
});

/**
 * Finds a product's highest-weight label that is a visible style.
 *
 * @param db - The database to read labels from.
 * @param productId - The product's id.
 * @returns The label, or `null` when the product has no visible style label.
 */
export async function topVisibleStyleLabel(db: Db, productId: string) {
  const label = await db
    .selectFrom("product_labels")
    .innerJoin("labels", "labels.id", "product_labels.label_id")
    .select(["labels.id", "labels.name"])
    .where("product_labels.product_id", "=", productId)
    .where("labels.kind", "=", "style")
    .where("labels.status", "=", "visible")
    .orderBy("product_labels.weight", "desc")
    .orderBy("labels.name")
    .limit(1)
    .executeTakeFirst();
  return label ?? null;
}

/** What the product routes are built from. */
export interface ProductRoutesDeps {
  db: Db;
  auth: Auth;
  /** Asks the pipeline to refresh a stale product, or null to only queue a refresh job. */
  refreshProduct?: RefreshProduct | null;
}

/**
 * Routes for `GET /v1/products/{id}`. Mount only outside production (or in production with `DEV_ROUTES_IN_PRODUCTION=1`); see {@link devRoutesEnabled}.
 *
 * @param deps - The database to read products from, the Better Auth instance that reads the optional session, and the pipeline refresher for stale products.
 * @returns A router to mount under `/v1`.
 */
export function productRoutes({ db, auth, refreshProduct = null }: ProductRoutesDeps) {
  const router = createRouter<OptionalSessionEnv>();
  router.use("/products/*", optionalSession(auth));
  return router.openapi(getProductRoute, async (c) => {
    const { id } = c.req.valid("param");
    const state = await db
      .selectFrom("catalog_products as products")
      .select([
        "products.id",
        "products.refreshed_at as refreshedAt",
        "products.handle",
        "products.source_kind as sourceKind",
        "products.brand_hidden as brandHidden",
      ])
      .where("products.id", "=", id)
      .executeTakeFirst();
    if (!state) return c.json({ error: "not_found" as const }, 404);
    if (!state.brandHidden) await refreshIfStale(db, refreshProduct, state);

    const row = await db
      .selectFrom("catalog_products as products")
      .select([...productCardColumns, "department", "fit_note", "url"])
      .where("id", "=", id)
      .executeTakeFirst();
    if (!row) return c.json({ error: "not_found" as const }, 404);

    const extraImages = await db
      .selectFrom("catalog_product_images as product_images")
      .select(["key", "w", "h"])
      .where("product_id", "=", id)
      .orderBy("position")
      .execute();

    const tagged = await taggedProductIds(db, c.get("user")?.id, [row.id]);
    const card = toProductCard(row, tagged.has(row.id));
    return c.json(
      {
        ...card,
        extraImages: extraImages.map((image) => ({
          key: image.key,
          width: image.w,
          height: image.h,
        })),
        department: row.department,
        fitNote: row.fit_note,
        outPath: `/v1/out/${row.id}?s=detail`,
        hasStoreLink: row.url !== null,
        styleLabel: card.tagged ? await topVisibleStyleLabel(db, row.id) : null,
      },
      200,
    );
  });
}
