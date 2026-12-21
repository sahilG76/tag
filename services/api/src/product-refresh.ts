import { sql } from "kysely";
import type { Db } from "./db.js";

/** The `jobs` kind that refreshes one product; the pipeline worker runs it. */
export const REFRESH_JOB_KIND = "refresh_product";

/** How long Tag detail waits for a refresh before answering with stored data, per Tech Spec §4.5. */
export const REFRESH_TIMEOUT_MS = 1500;

/** How old `refreshed_at` may be before Tag detail asks for a refresh. */
export const REFRESH_AFTER_MS = 60 * 60 * 1000;

/** What asking the pipeline for a refresh came to. */
export type RefreshResult = "refreshed" | "unrefreshable" | "failed";

/**
 * Asks the pipeline to refresh one product.
 *
 * @param productId - The product to refresh.
 * @param signal - Aborts the request once the caller stops waiting.
 * @returns `refreshed` once the stored product is current, `unrefreshable` when retrying can't help, and
 * `failed` when a later retry might.
 */
export type RefreshProduct = (productId: string, signal: AbortSignal) => Promise<RefreshResult>;

/**
 * Builds a {@link RefreshProduct} that calls the pipeline worker's `POST /internal/refresh/{productId}`.
 *
 * @param baseUrl - The worker's internal origin, such as `http://pipeline-worker.railway.internal:8080`.
 * @param fetchFn - The fetch implementation, `fetch` by default.
 * @returns The refresher. It never throws: network errors and aborts come back as `failed`.
 */
export function pipelineRefresher(baseUrl: string, fetchFn: typeof fetch = fetch): RefreshProduct {
  const origin = baseUrl.replace(/\/+$/, "");
  return async (productId, signal) => {
    try {
      const res = await fetchFn(`${origin}/internal/refresh/${productId}`, {
        method: "POST",
        signal,
      });
      await res.body?.cancel();
      if (res.ok) return "refreshed";
      return res.status === 404 || res.status === 422 ? "unrefreshable" : "failed";
    } catch {
      return "failed";
    }
  };
}

/** What decides whether a product needs a refresh. */
export interface RefreshState {
  id: string;
  refreshedAt: Date | null;
  handle: string | null;
  sourceKind: string;
}

/**
 * Whether Tag detail should refresh a product: a Shopify product with a handle, not refreshed in the last hour.
 *
 * @param product - The product's refresh state.
 * @param now - The current time.
 * @returns Whether to refresh it.
 */
export function needsRefresh(product: RefreshState, now: Date = new Date()): boolean {
  if (product.sourceKind !== "shopify" || !product.handle) return false;
  return (
    product.refreshedAt === null || now.getTime() - product.refreshedAt.getTime() > REFRESH_AFTER_MS
  );
}

/**
 * Refreshes a product that needs it, waiting at most `timeoutMs`. When the pipeline is not configured, doesn't
 * answer in time, or fails in a way a retry might fix, a `refresh_product` job is queued instead, unless one is
 * already queued or running for the product.
 *
 * @param db - The database, for queuing the job.
 * @param refresh - Asks the pipeline for a refresh, or null to only queue the job.
 * @param product - The product's refresh state.
 * @param timeoutMs - How long to wait for the pipeline.
 * @returns Whether the stored product was refreshed and should be read again.
 */
export async function refreshIfStale(
  db: Db,
  refresh: RefreshProduct | null,
  product: RefreshState,
  timeoutMs: number = REFRESH_TIMEOUT_MS,
): Promise<boolean> {
  if (!needsRefresh(product)) return false;
  const result = refresh ? await refresh(product.id, AbortSignal.timeout(timeoutMs)) : "failed";
  if (result === "failed") await enqueueRefresh(db, product.id);
  return result === "refreshed";
}

async function enqueueRefresh(db: Db, productId: string) {
  await sql`
    insert into jobs (kind, payload)
    select ${REFRESH_JOB_KIND}, jsonb_build_object('product_id', ${productId}::text)
    where not exists (
      select 1 from jobs
      where kind = ${REFRESH_JOB_KIND} and status in ('queued', 'running')
        and payload->>'product_id' = ${productId}::text
    )
  `.execute(db);
}
