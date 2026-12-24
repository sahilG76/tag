import { sql } from "kysely";
import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { createDb } from "../src/db.js";
import {
  needsRefresh,
  pipelineRefresher,
  REFRESH_JOB_KIND,
  REFRESH_TIMEOUT_MS,
  type RefreshProduct,
  refreshIfStale,
} from "../src/product-refresh.js";
import { plainApp } from "./auth.js";
import { testDb } from "./db.js";

const shopifyId = "01900000-0000-7000-8000-0000000ab101";
const affiliateId = "01900000-0000-7000-8000-0000000ab102";
const staleId = "01900000-0000-7000-8000-0000000ab201";
const freshId = "01900000-0000-7000-8000-0000000ab202";
const noHandleId = "01900000-0000-7000-8000-0000000ab203";
const affiliateProductId = "01900000-0000-7000-8000-0000000ab204";
const sourceIds = [shopifyId, affiliateId];
const productIds = [staleId, freshId, noHandleId, affiliateProductId];

const hourAndAMinuteAgo = () => new Date(Date.now() - 61 * 60 * 1000);

describe("GET /v1/products/{id} refresh", () => {
  const db = testDb();
  const calls: string[] = [];

  const updatingPipeline: RefreshProduct = async (productId) => {
    calls.push(productId);
    await db
      .updateTable("products")
      .set({ price_cents: 9900, refreshed_at: new Date() })
      .where("id", "=", productId)
      .execute();
    return "refreshed";
  };

  const hangingPipeline: RefreshProduct = (productId, signal) => {
    calls.push(productId);
    return new Promise((resolve) => {
      signal.addEventListener("abort", () => resolve("failed"));
    });
  };

  const appWith = (refreshProduct: RefreshProduct | null) =>
    plainApp(db, { minAppVersion: "0.0.0", devRoutes: true, refreshProduct });

  const refreshJobs = () =>
    db
      .selectFrom("jobs")
      .select(sql<string>`payload->>'product_id'`.as("productId"))
      .where("kind", "=", REFRESH_JOB_KIND)
      .execute();

  const price = async (id: string) => {
    const res = await appWith(null).request(`/v1/products/${id}`);
    return ((await res.json()) as { priceCents: number }).priceCents;
  };

  beforeAll(async () => {
    await db
      .insertInto("sources")
      .values([
        { id: shopifyId, kind: "shopify", name: "Refresh Test", domain: "refresh.example" },
        {
          id: affiliateId,
          kind: "affiliate",
          name: "Refresh Affiliate",
          domain: "affiliate.example",
          feed_url: "https://feeds.example/x.csv",
        },
      ])
      .execute();
  });

  beforeEach(async () => {
    calls.length = 0;
    await db.deleteFrom("jobs").where("kind", "=", REFRESH_JOB_KIND).execute();
    await db.deleteFrom("products").where("id", "in", productIds).execute();
    const product = {
      title: "Canvas Chore Coat",
      store_name: "Refresh Test",
      url: "https://refresh.example/products/coat",
      price_cents: 18800,
      currency: "USD",
    };
    await db
      .insertInto("products")
      .values([
        { ...product, id: staleId, source_id: shopifyId, external_id: "r1", handle: "coat" },
        {
          ...product,
          id: freshId,
          source_id: shopifyId,
          external_id: "r2",
          handle: "coat-2",
          refreshed_at: new Date(),
        },
        { ...product, id: noHandleId, source_id: shopifyId, external_id: "r3" },
        {
          ...product,
          id: affiliateProductId,
          source_id: affiliateId,
          external_id: "r4",
          handle: "coat",
        },
      ])
      .execute();
  });

  afterAll(async () => {
    await db.deleteFrom("jobs").where("kind", "=", REFRESH_JOB_KIND).execute();
    await db.deleteFrom("products").where("id", "in", productIds).execute();
    await db.deleteFrom("sources").where("id", "in", sourceIds).execute();
    await db.destroy();
  });

  it("returns the refreshed price when the shop's price changed", async () => {
    const res = await appWith(updatingPipeline).request(`/v1/products/${staleId}`);

    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ id: staleId, priceCents: 9900 });
    expect(calls).toEqual([staleId]);
    expect(await refreshJobs()).toEqual([]);
  });

  it("refreshes a product last refreshed over an hour ago", async () => {
    await db
      .updateTable("products")
      .set({ refreshed_at: hourAndAMinuteAgo() })
      .where("id", "=", freshId)
      .execute();

    await appWith(updatingPipeline).request(`/v1/products/${freshId}`);

    expect(calls).toEqual([freshId]);
  });

  it("doesn't ask the pipeline for a product refreshed in the last hour", async () => {
    const res = await appWith(updatingPipeline).request(`/v1/products/${freshId}`);

    expect(await res.json()).toMatchObject({ priceCents: 18800 });
    expect(calls).toEqual([]);
  });

  it.each([
    ["without a handle", noHandleId],
    ["from an affiliate source", affiliateProductId],
  ])("doesn't refresh a product %s", async (_, id) => {
    await appWith(updatingPipeline).request(`/v1/products/${id}`);

    expect(calls).toEqual([]);
    expect(await refreshJobs()).toEqual([]);
  });

  it("answers with stored data within the timeout when the pipeline hangs, and queues a refresh", async () => {
    const started = performance.now();
    const res = await appWith(hangingPipeline).request(`/v1/products/${staleId}`);
    const elapsed = performance.now() - started;

    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ priceCents: 18800 });
    expect(elapsed).toBeGreaterThanOrEqual(REFRESH_TIMEOUT_MS - 50);
    expect(elapsed).toBeLessThan(REFRESH_TIMEOUT_MS + 250);
    expect(await refreshJobs()).toEqual([{ productId: staleId }]);
  });

  it("queues one refresh job however often a stale product is opened", async () => {
    const app = appWith(async () => "failed");

    await app.request(`/v1/products/${staleId}`);
    await app.request(`/v1/products/${staleId}`);

    expect(await refreshJobs()).toEqual([{ productId: staleId }]);
  });

  it("only queues a refresh job when no pipeline is configured", async () => {
    expect(await price(staleId)).toBe(18800);
    expect(await refreshJobs()).toEqual([{ productId: staleId }]);
  });

  it("answers with the stored product and queues a job when the refresher throws", async () => {
    const errors = vi.spyOn(console, "error").mockImplementation(() => {});
    const res = await appWith(async () => {
      throw new Error("boom");
    }).request(`/v1/products/${staleId}`);

    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ priceCents: 18800 });
    expect(await refreshJobs()).toEqual([{ productId: staleId }]);
    expect(errors).toHaveBeenCalledOnce();
    errors.mockRestore();
  });

  it("resolves without throwing when queuing the job fails", async () => {
    const errors = vi.spyOn(console, "error").mockImplementation(() => {});
    const unreachable = createDb("postgres://localhost:1/tag_test", {
      connectMs: 200,
      queryMs: 200,
    });
    const state = { id: staleId, refreshedAt: null, handle: "coat", sourceKind: "shopify" };

    await expect(refreshIfStale(unreachable, async () => "failed", state)).resolves.toBe(false);
    await unreachable.destroy();

    expect(errors).toHaveBeenCalledOnce();
    expect(String(errors.mock.calls[0])).toContain(staleId);
    errors.mockRestore();
  });

  it("queues nothing when the pipeline says the product can't be refreshed", async () => {
    await appWith(async () => "unrefreshable").request(`/v1/products/${staleId}`);

    expect(await refreshJobs()).toEqual([]);
  });
});

describe("pipelineRefresher", () => {
  const productId = "01900000-0000-7000-8000-0000000ab201";

  const answering = (status: number) => {
    const requests: Request[] = [];
    const fetchFn: typeof fetch = async (input, init) => {
      requests.push(new Request(input, init));
      return new Response(JSON.stringify({ status: "x" }), { status });
    };
    return { requests, fetchFn };
  };

  it("posts to the worker's internal refresh endpoint", async () => {
    const { requests, fetchFn } = answering(200);

    const result = await pipelineRefresher("http://pipeline.internal:8080/", fetchFn)(
      productId,
      AbortSignal.timeout(1000),
    );

    expect(result).toBe("refreshed");
    expect(requests.map((r) => [r.method, r.url])).toEqual([
      ["POST", `http://pipeline.internal:8080/internal/refresh/${productId}`],
    ]);
  });

  it.each([
    [404, "unrefreshable"],
    [422, "unrefreshable"],
    [500, "failed"],
    [502, "failed"],
  ])("maps %i to %s", async (status, expected) => {
    const { fetchFn } = answering(status);

    expect(await pipelineRefresher("http://p", fetchFn)(productId, AbortSignal.timeout(1000))).toBe(
      expected,
    );
  });

  it("reports a network error or abort as failed", async () => {
    const fetchFn: typeof fetch = async () => {
      throw new TypeError("fetch failed");
    };

    expect(await pipelineRefresher("http://p", fetchFn)(productId, AbortSignal.timeout(1000))).toBe(
      "failed",
    );
  });
});

describe("needsRefresh", () => {
  const product = { id: "p", handle: "coat", sourceKind: "shopify", refreshedAt: null };

  it("is true for a Shopify product never refreshed or refreshed over an hour ago", () => {
    expect(needsRefresh(product)).toBe(true);
    expect(needsRefresh({ ...product, refreshedAt: hourAndAMinuteAgo() })).toBe(true);
  });

  it("is false within the hour, without a handle, or off Shopify", () => {
    expect(needsRefresh({ ...product, refreshedAt: new Date() })).toBe(false);
    expect(needsRefresh({ ...product, handle: null })).toBe(false);
    expect(needsRefresh({ ...product, sourceKind: "affiliate" })).toBe(false);
  });
});
