import { type Expression, type Kysely, type RawBuilder, sql } from "kysely";
import type { Database, Db } from "./db.js";
import { rankingConfig } from "./ranking-config.js";

const { taste, browseLean } = rankingConfig;

/** Something a person did with a Tag that moves their taste. */
export type TasteEvent = keyof typeof taste.eventWeights;

/** The two kinds of entry in the taste vector: `dim_id` is a label id or a {@link brandDimId}. */
export type TasteDim = "label" | "brand";

/** One entry of a person's taste vector, decayed to now. */
export interface TasteEntry {
  dimId: string;
  score: number;
}

/**
 * Picks the event for a new Tag. A Tag from a friend's board is always `friendBoard`, whether or
 * not it goes on a board.
 *
 * @param source - Where the product was tagged from.
 * @param boardCount - How many boards the Tag was saved to.
 * @returns The event to record.
 */
export function tagEvent(source: string, boardCount: number): TasteEvent {
  if (source === "friend_board") return "friendBoard";
  return boardCount > 0 ? "board" : "skip";
}

/**
 * The `dim_id` of a brand in `user_taste`: the brand name trimmed and lowercased.
 *
 * @param brand - A brand name, such as `products.brand`.
 * @returns The id, null when the brand is null or blank.
 */
export function brandDimId(brand: Expression<string | null>): RawBuilder<string | null> {
  return sql<string | null>`nullif(lower(btrim(${brand})), '')`;
}

/**
 * What a product's brand limits count by: its {@link brandDimId}, or its store when it has none.
 *
 * @returns The expression, for queries that read `products` under its own name.
 */
export function brandKey(): RawBuilder<string> {
  return sql<string>`coalesce(${brandDimId(sql.ref("products.brand"))}, 'store:' || products.store_name) collate "C"`;
}

/**
 * A `user_taste` row's score decayed to now, with the configured half-life.
 *
 * @returns The expression, for queries that read `user_taste` under its own name.
 */
export function decayedScore(): RawBuilder<number> {
  return sql<number>`(user_taste.score * power(0.5, extract(epoch from now() - user_taste.updated_at)::float8 / 86400 / ${sql.lit(taste.halfLifeDays)}))`;
}

/**
 * Reads the strongest positive entries of a person's taste vector.
 *
 * @param db - The database.
 * @param userId - The person.
 * @param dim - Labels or brands.
 * @param limit - Most entries to return.
 * @returns The entries, highest decayed score first.
 */
export async function topTaste(
  db: Db,
  userId: string,
  dim: TasteDim,
  limit: number,
): Promise<TasteEntry[]> {
  return db
    .selectFrom("user_taste")
    .select(["dim_id as dimId", decayedScore().as("score")])
    .where("user_id", "=", userId)
    .where("dim", "=", dim)
    .where("score", ">", 0)
    .orderBy(decayedScore(), "desc")
    .orderBy("dim_id")
    .limit(limit)
    .execute();
}

/**
 * The soft multiplier for products in the departments a person usually browses. It fades as they
 * tag more.
 *
 * @param departments - The product's departments.
 * @param lean - The person's `browse_lean`, null when they skipped it.
 * @param lifetimeTags - How many products they have tagged.
 * @returns 1 outside the lean, more inside it.
 */
export function browseLeanMultiplier(
  departments: readonly string[],
  lean: readonly string[] | null,
  lifetimeTags: number,
): number {
  if (!lean?.some((department) => departments.includes(department))) return 1;
  return 1 + browseLean.boost / (1 + lifetimeTags / browseLean.fadeTags);
}

/**
 * Serializes writes to one person's taste vector until the transaction ends. Take it after any
 * board and Tag locks.
 *
 * @param trx - The open transaction.
 * @param userId - The person.
 */
export async function lockTaste(trx: Kysely<Database>, userId: string): Promise<void> {
  await sql`select pg_advisory_xact_lock(hashtext(${`user_taste:${userId}`}))`.execute(trx);
}

/**
 * Moves a person's taste for a product's labels and brand. Each score is decayed to now before
 * the event is added. Call it once, in the transaction that creates or deletes the Tag.
 *
 * @param trx - The open transaction, with any board and Tag locks already taken.
 * @param userId - The person.
 * @param productId - The tagged or untagged product.
 * @param event - What happened.
 */
export async function recordTasteEvent(
  trx: Kysely<Database>,
  userId: string,
  productId: string,
  event: TasteEvent,
): Promise<void> {
  const weight = sql.lit(taste.eventWeights[event]);
  await lockTaste(trx, userId);
  await sql`
    insert into user_taste (user_id, dim, dim_id, score)
    select ${userId}::uuid, 'label', label_id::text, ${weight} * weight
    from product_labels
    where product_id = ${productId}
    union all
    select ${userId}::uuid, 'brand', ${brandDimId(sql.ref("brand"))}, ${weight} * ${sql.lit(taste.brandFactor)}
    from products
    where id = ${productId} and ${brandDimId(sql.ref("brand"))} is not null
    on conflict (user_id, dim, dim_id) do update
    set score = ${decayedScore()} + excluded.score, updated_at = now()
  `.execute(trx);
}
