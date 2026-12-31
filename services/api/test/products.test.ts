import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { devRoutesEnabled, loadEnv } from "../src/env.js";
import { topVisibleStyleLabel } from "../src/routes/products.js";
import { plainApp } from "./auth.js";
import { testDb } from "./db.js";

const sourceId = "01900000-0000-7000-8000-0000000fa101";
const productId = "01900000-0000-7000-8000-0000000fc001";
const bareId = "01900000-0000-7000-8000-0000000fc002";
const missingId = "01900000-0000-7000-8000-0000000fcfff";
const visibleStyleId = "01900000-0000-7000-8000-0000000fd001";
const strongerHiddenStyleId = "01900000-0000-7000-8000-0000000fd002";
const strongerCategoryId = "01900000-0000-7000-8000-0000000fd003";
const weakerVisibleStyleId = "01900000-0000-7000-8000-0000000fd004";
const labelIds = [visibleStyleId, strongerHiddenStyleId, strongerCategoryId, weakerVisibleStyleId];

describe("GET /v1/products/{id}", () => {
  const db = testDb();
  const app = plainApp(db, { minAppVersion: "0.0.0", devRoutes: true });

  beforeAll(async () => {
    await db
      .insertInto("sources")
      .values({ id: sourceId, kind: "shopify", name: "Detail Test", domain: "detail.example" })
      .execute();
    await db
      .insertInto("products")
      .values([
        {
          id: productId,
          source_id: sourceId,
          external_id: "dt-1",
          title: "Canvas Chore Coat",
          brand: "Fieldnote",
          store_name: "Fieldnote Supply",
          url: "https://detail.example/products/coat",
          price_cents: 18800,
          currency: "USD",
          department: ["men", "women"],
          fit_note: "Runs large; size down",
          listed: false,
          image_key: "products/abc/1440.webp",
          image_w: 1080,
          image_h: 1350,
          blurhash: "LEHV6nWB2yk8pyo0adR*.7kCMdnj",
        },
        {
          id: bareId,
          source_id: sourceId,
          external_id: "dt-2",
          title: "Enamel Camp Mug",
          store_name: "Fieldnote Supply",
          url: "https://detail.example/products/mug",
          currency: "USD",
          availability: "unavailable",
        },
      ])
      .execute();
    await db
      .insertInto("product_images")
      .values([
        { product_id: productId, position: 2, key: "products/def/1440.webp", w: 1200, h: 1500 },
        { product_id: productId, position: 1, key: "products/ghi/1440.webp", w: 1000, h: 1000 },
      ])
      .execute();
    await db
      .insertInto("labels")
      .values([
        {
          id: visibleStyleId,
          slug: "dt-visible",
          name: "Detail Visible",
          kind: "style",
          status: "visible",
        },
        {
          id: strongerHiddenStyleId,
          slug: "dt-hidden",
          name: "Detail Hidden",
          kind: "style",
          status: "hidden",
        },
        {
          id: strongerCategoryId,
          slug: "dt-category",
          name: "Detail Category",
          kind: "category",
          status: "visible",
        },
        {
          id: weakerVisibleStyleId,
          slug: "dt-weaker",
          name: "Detail Weaker",
          kind: "style",
          status: "visible",
        },
      ])
      .execute();
    await db
      .insertInto("product_labels")
      .values([
        { product_id: productId, label_id: visibleStyleId, weight: 0.7, label_version: 1 },
        { product_id: productId, label_id: strongerHiddenStyleId, weight: 0.9, label_version: 1 },
        { product_id: productId, label_id: strongerCategoryId, weight: 1, label_version: 1 },
        { product_id: productId, label_id: weakerVisibleStyleId, weight: 0.4, label_version: 1 },
      ])
      .execute();
  });

  afterAll(async () => {
    await db.deleteFrom("product_labels").where("label_id", "in", labelIds).execute();
    await db.deleteFrom("labels").where("id", "in", labelIds).execute();
    await db.deleteFrom("product_images").where("product_id", "=", productId).execute();
    await db.deleteFrom("products").where("source_id", "=", sourceId).execute();
    await db.deleteFrom("sources").where("id", "=", sourceId).execute();
    await db.destroy();
  });

  it("returns the card fields plus Tag detail fields, even when unlisted", async () => {
    const res = await app.request(`/v1/products/${productId}`);

    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({
      id: productId,
      title: "Canvas Chore Coat",
      brand: "Fieldnote",
      store: "Fieldnote Supply",
      priceCents: 18800,
      currency: "USD",
      image: {
        key: "products/abc/1440.webp",
        width: 1080,
        height: 1350,
        blurhash: "LEHV6nWB2yk8pyo0adR*.7kCMdnj",
      },
      tagged: false,
      available: true,
      extraImages: [
        { key: "products/ghi/1440.webp", width: 1000, height: 1000 },
        { key: "products/def/1440.webp", width: 1200, height: 1500 },
      ],
      department: ["men", "women"],
      fitNote: "Runs large; size down",
      outPath: `/v1/out/${productId}?s=detail`,
      hasStoreLink: true,
      styleLabel: null,
    });
  });

  it("returns nulls and empty lists for a product without images or notes", async () => {
    const res = await app.request(`/v1/products/${bareId}`);

    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({
      id: bareId,
      brand: null,
      priceCents: null,
      image: null,
      available: false,
      extraImages: [],
      department: [],
      fitNote: null,
      styleLabel: null,
    });
  });

  it("answers 404 for an unknown id", async () => {
    const res = await app.request(`/v1/products/${missingId}`);

    expect(res.status).toBe(404);
    expect(await res.json()).toEqual({ error: "not_found" });
  });

  it("answers 400 for an id that is not a UUID", async () => {
    const res = await app.request("/v1/products/not-a-uuid");

    expect(res.status).toBe(400);
    expect(await res.json()).toMatchObject({ error: "invalid_request" });
  });

  it("answers 404 in production", async () => {
    const env = loadEnv({
      DATABASE_URL: "postgres://localhost:5432/tag_test",
      RAILWAY_ENVIRONMENT_ID: "prod-env-id",
      PRODUCTION_ENVIRONMENT_ID: "prod-env-id",
    });
    const prodApp = plainApp(db, { minAppVersion: "0.0.0", devRoutes: devRoutesEnabled(env) });

    const res = await prodApp.request(`/v1/products/${productId}`);

    expect(res.status).toBe(404);
  });

  it("topVisibleStyleLabel picks the highest-weight visible style, skipping hidden styles and categories", async () => {
    expect(await topVisibleStyleLabel(db, productId)).toEqual({
      id: visibleStyleId,
      name: "Detail Visible",
    });
  });

  it("topVisibleStyleLabel returns null when the product has no visible style label", async () => {
    expect(await topVisibleStyleLabel(db, bareId)).toBeNull();
  });
});
