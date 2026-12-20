import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { devRoutesEnabled, loadEnv } from "../src/env.js";
import { plainApp } from "./auth.js";
import { testDb } from "./db.js";

const sourceId = "01900000-0000-7000-8000-0000000fa001";
const withImageId = "01900000-0000-7000-8000-0000000fb001";
const withoutImageId = "01900000-0000-7000-8000-0000000fb002";
const unlistedId = "01900000-0000-7000-8000-0000000fb003";

describe("GET /v1/dev/products", () => {
  const db = testDb();

  beforeAll(async () => {
    await db
      .insertInto("sources")
      .values({
        id: sourceId,
        kind: "shopify",
        name: "Dev Route Test",
        domain: "dev-route.example",
      })
      .execute();
    await db
      .insertInto("products")
      .values([
        {
          id: withImageId,
          source_id: sourceId,
          external_id: "dr-1",
          title: "Canvas Chore Coat",
          brand: "Fieldnote",
          store_name: "Fieldnote Supply",
          url: "https://dev-route.example/products/coat",
          price_cents: 18800,
          currency: "USD",
          image_key: "products/abc/540.webp",
          image_w: 1080,
          image_h: 1350,
          blurhash: "LEHV6nWB2yk8pyo0adR*.7kCMdnj",
        },
        {
          id: withoutImageId,
          source_id: sourceId,
          external_id: "dr-2",
          title: "Enamel Camp Mug",
          store_name: "Fieldnote Supply",
          url: "https://dev-route.example/products/mug",
          price_cents: null,
          currency: "USD",
          availability: "unavailable",
        },
        {
          id: unlistedId,
          source_id: sourceId,
          external_id: "dr-3",
          title: "Unlisted Cap",
          store_name: "Fieldnote Supply",
          url: "https://dev-route.example/products/cap",
          currency: "USD",
          listed: false,
        },
      ])
      .execute();
  });

  afterAll(async () => {
    await db.deleteFrom("products").where("source_id", "=", sourceId).execute();
    await db.deleteFrom("sources").where("id", "=", sourceId).execute();
    await db.destroy();
  });

  it("lists listed products as cards", async () => {
    const app = plainApp(db, { minAppVersion: "0.0.0", devRoutes: true });

    const res = await app.request("/v1/dev/products");

    expect(res.status).toBe(200);
    const { products } = (await res.json()) as { products: { id: string }[] };
    const ours = products.filter((product) =>
      product.id.startsWith("01900000-0000-7000-8000-0000000fb"),
    );
    expect(ours).toEqual(
      expect.arrayContaining([
        {
          id: withImageId,
          title: "Canvas Chore Coat",
          brand: "Fieldnote",
          store: "Fieldnote Supply",
          priceCents: 18800,
          currency: "USD",
          image: {
            key: "products/abc/540.webp",
            width: 1080,
            height: 1350,
            blurhash: "LEHV6nWB2yk8pyo0adR*.7kCMdnj",
          },
          tagged: false,
          available: true,
        },
        {
          id: withoutImageId,
          title: "Enamel Camp Mug",
          brand: null,
          store: "Fieldnote Supply",
          priceCents: null,
          currency: "USD",
          image: null,
          tagged: false,
          available: false,
        },
      ]),
    );
    expect(ours.map((product) => product.id)).not.toContain(unlistedId);
  });

  it("answers 404 when the environment is unknown", async () => {
    const env = loadEnv({ DATABASE_URL: "postgres://localhost:5432/tag_test" });
    const app = plainApp(db, { minAppVersion: "0.0.0", devRoutes: devRoutesEnabled(env) });

    const res = await app.request("/v1/dev/products");

    expect(res.status).toBe(404);
  });

  it("answers 404 in production without DEV_ROUTES_IN_PRODUCTION", async () => {
    const env = loadEnv({
      DATABASE_URL: "postgres://localhost:5432/tag_test",
      RAILWAY_ENVIRONMENT_ID: "prod-env-id",
      PRODUCTION_ENVIRONMENT_ID: "prod-env-id",
    });
    const app = plainApp(db, { minAppVersion: "0.0.0", devRoutes: devRoutesEnabled(env) });

    const res = await app.request("/v1/dev/products");

    expect(res.status).toBe(404);
  });

  it("serves products in production with DEV_ROUTES_IN_PRODUCTION=1", async () => {
    const env = loadEnv({
      DATABASE_URL: "postgres://localhost:5432/tag_test",
      RAILWAY_ENVIRONMENT_ID: "prod-env-id",
      PRODUCTION_ENVIRONMENT_ID: "prod-env-id",
      DEV_ROUTES_IN_PRODUCTION: "1",
    });
    const app = plainApp(db, { minAppVersion: "0.0.0", devRoutes: devRoutesEnabled(env) });

    const res = await app.request("/v1/dev/products");

    expect(res.status).toBe(200);
  });
});
