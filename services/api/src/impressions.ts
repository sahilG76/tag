import { type Kysely, sql } from "kysely";
import type { Database, Db } from "./db.js";
import type { ScoreFeatures } from "./explore.js";

/** A card put on a served page. */
export interface ServedCard {
  productId: string;
  /** 1-based position in the snapshot. */
  rank: number;
  features: ScoreFeatures;
}

interface ImpressionRow {
  product_id: string;
  rank: number;
  features?: ScoreFeatures;
}

async function insertOnce(
  trx: Kysely<Database>,
  userId: string,
  snapshotId: string,
  since: Date,
  rows: ImpressionRow[],
): Promise<number> {
  await sql`select pg_advisory_xact_lock(hashtext(${`impressions:${userId}`}))`.execute(trx);
  const inserted = await sql`
    insert into impressions (user_id, product_id, surface, request_id, rank, features)
    select ${userId}::uuid, item.product_id, 'explore', ${snapshotId}::uuid, item.rank, item.features
    from jsonb_to_recordset(${JSON.stringify(rows)}::jsonb)
      as item(product_id uuid, rank integer, features jsonb)
    where not exists (
      select 1 from impressions
      where impressions.user_id = ${userId}
        and impressions.shown_at >= ${since}
        and impressions.request_id = ${snapshotId}
        and impressions.product_id = item.product_id
        and (impressions.features is null) = (item.features is null)
    )
  `.execute(trx);
  return Number(inserted.numAffectedRows ?? 0);
}

/**
 * Logs the cards of a served Explore page with their score features, once per snapshot however
 * often the page is fetched.
 *
 * @param db - The database.
 * @param userId - The viewer.
 * @param snapshot - The snapshot the page came from.
 * @param cards - The page's cards.
 */
export async function recordServed(
  db: Db,
  userId: string,
  snapshot: { id: string; createdAt: Date },
  cards: ServedCard[],
): Promise<void> {
  if (cards.length === 0) return;
  const rows = cards.map(({ productId, rank, features }) => ({
    product_id: productId,
    rank,
    features,
  }));
  await db
    .transaction()
    .execute((trx) => insertOnce(trx, userId, snapshot.id, snapshot.createdAt, rows));
}

/**
 * Logs cards the viewer saw, as rows without features. Products that aren't in one of the viewer's
 * own snapshots, and ones already logged as viewed for it, are skipped.
 *
 * @param db - The database.
 * @param userId - The viewer.
 * @param snapshotId - The `requestId` the cards came with.
 * @param productIds - The viewed products.
 * @returns How many impressions were new.
 */
export async function recordViewed(
  db: Db,
  userId: string,
  snapshotId: string,
  productIds: string[],
): Promise<number> {
  const snapshot = await db
    .selectFrom("feed_snapshots")
    .select((eb) => ["product_ids", eb.ref("created_at").$castTo<Date>().as("created_at")])
    .where("id", "=", snapshotId)
    .where("user_id", "=", userId)
    .executeTakeFirst();
  if (!snapshot) return 0;
  const ranks = new Map(snapshot.product_ids.map((id, index) => [id, index + 1]));
  const rows = [...new Set(productIds)].flatMap((id) => {
    const rank = ranks.get(id);
    return rank === undefined ? [] : [{ product_id: id, rank }];
  });
  if (rows.length === 0) return 0;
  return db
    .transaction()
    .execute((trx) => insertOnce(trx, userId, snapshotId, snapshot.created_at, rows));
}
