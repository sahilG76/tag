import { sql } from "kysely";
import type { Db } from "./db.js";
import { recordServed } from "./impressions.js";
import { rankingConfig } from "./ranking-config.js";
import { type RankedProduct, rerank } from "./rerank.js";
import {
  isShowable,
  type ProductCard,
  productCardColumns,
  toProductCard,
} from "./routes/product-card.js";
import { brandDimId, brandKey, decayedScore, topTaste } from "./taste.js";

const { candidates, score: weights, snapshot: snapshotConfig } = rankingConfig;

/** The parts of a product's score, logged with each served card. */
export interface ScoreFeatures {
  /** `Σ taste[l]·w[l]` over the product's labels. */
  taste: number;
  /** 1 when the product is in one of the viewer's top categories. */
  category: number;
  /** The viewer's decayed taste for the brand. */
  brand: number;
  /** 1 when first seen now, 0 after 14 days. */
  freshness: number;
  /** Times it was in the viewer's feed in the last 14 days. */
  seen: number;
  score: number;
}

/** What a viewer's ranking depends on besides the products. */
export interface Viewer {
  id: string;
  topLabels: string[];
  topBrands: string[];
  /** The departments they picked under "What do you usually browse?", null for everything. */
  browse: string[] | null;
  /** Fixes the random products until the viewer is next served a page. */
  seed: string;
}

/** Candidate ids: taste matches, and random ones in the order to use them. */
export interface Candidates {
  matched: string[];
  random: string[];
}

interface ScoredProduct extends RankedProduct {
  features: ScoreFeatures;
}

/**
 * Combines a product's features into its score (Tech Spec §6.2 step 2).
 *
 * @param features - The features without the score.
 * @returns The score, rounded so equal products tie exactly.
 */
export function scoreOf(features: Omit<ScoreFeatures, "score">): number {
  const total =
    features.taste +
    weights.category * features.category +
    weights.brand * features.brand +
    weights.freshness * features.freshness -
    weights.seen * features.seen;
  return Math.round(total * 1e6) / 1e6;
}

/**
 * Reads what a viewer's ranking depends on.
 *
 * @param db - The database.
 * @param userId - The viewer.
 * @returns The viewer.
 */
export async function loadViewer(db: Db, userId: string): Promise<Viewer> {
  const [labels, brands, profile, lastServed] = await Promise.all([
    topTaste(db, userId, "label", candidates.topLabels),
    topTaste(db, userId, "brand", candidates.topBrands),
    db
      .selectFrom("profiles")
      .select("browse_lean")
      .where("user_id", "=", userId)
      .executeTakeFirst(),
    db
      .selectFrom("impressions")
      .select("request_id")
      .where("user_id", "=", userId)
      .orderBy("shown_at", "desc")
      .orderBy("request_id")
      .limit(1)
      .executeTakeFirst(),
  ]);
  return {
    id: userId,
    topLabels: labels.map((entry) => entry.dimId),
    topBrands: brands.map((entry) => entry.dimId),
    browse: profile?.browse_lean ?? null,
    seed: `${userId}:${lastServed?.request_id ?? ""}`,
  };
}

function inBrowse({ browse }: Viewer) {
  if (!browse) return sql<boolean>`true`;
  const shown = [...new Set([...browse, "unisex"])];
  return sql<boolean>`(products.department = '{}' or products.department && ${sql.val(shown)}::text[])`;
}

function showable(viewer: Viewer) {
  return sql<boolean>`(
    ${isShowable()}
    and not exists (
      select 1 from tags where tags.user_id = ${viewer.id} and tags.product_id = products.id
    )
    and not exists (
      select 1 from hidden_products
      where hidden_products.user_id = ${viewer.id} and hidden_products.product_id = products.id
    )
    and ${inBrowse(viewer)}
  )`;
}

function brandMost(total: number) {
  return Math.ceil(total * candidates.brandShare);
}

/**
 * Finds the products to score (Tech Spec §6.2 step 1): listed, available, with a photo, not
 * tagged or hidden by the viewer and in what they browse. Unisex products and ones with no department are in
 * every choice.
 *
 * @param db - The database.
 * @param viewer - The viewer.
 * @returns About 1,000 ids: the best matches of the top labels, the newest of the top brands, and
 * random others, taken a brand at a time so large and small brands are as likely. No brand has more
 * than its share of the label matches, and a brand past its share of the random products comes last.
 */
export async function findCandidates(db: Db, viewer: Viewer): Promise<Candidates> {
  const labelLimit = candidates.total - candidates.brand - candidates.random;
  const byLabel =
    viewer.topLabels.length === 0
      ? []
      : await db
          .with("matches", (cte) =>
            cte
              .selectFrom("catalog_products as products")
              .innerJoin("product_labels", "product_labels.product_id", "products.id")
              .innerJoin("user_taste", (join) =>
                join
                  .on("user_taste.user_id", "=", viewer.id)
                  .on("user_taste.dim", "=", "label")
                  .on(sql<boolean>`user_taste.dim_id = product_labels.label_id::text`),
              )
              .select([
                "products.id",
                brandKey().as("brand_key"),
                sql<string>`round(sum(${decayedScore()} * product_labels.weight)::numeric, 6)`.as(
                  "match",
                ),
              ])
              .where(sql<boolean>`products.label_ids && ${sql.val(viewer.topLabels)}::uuid[]`)
              .where(showable(viewer))
              .groupBy(["products.id", "products.brand", "products.store_name"]),
          )
          .selectFrom((eb) =>
            eb
              .selectFrom("matches")
              .select([
                "id",
                "match",
                sql<number>`row_number() over (partition by brand_key order by match desc, id)`.as(
                  "place",
                ),
              ])
              .as("placed"),
          )
          .select("id")
          .where("place", "<=", brandMost(labelLimit))
          .orderBy("match", "desc")
          .orderBy("id")
          .limit(labelLimit)
          .execute();
  const byBrand =
    viewer.topBrands.length === 0
      ? []
      : await db
          .selectFrom("catalog_products as products")
          .select("id")
          .where(brandDimId(sql.ref("products.brand")), "in", viewer.topBrands)
          .where(showable(viewer))
          .orderBy("first_seen_at", "desc")
          .orderBy("id")
          .limit(candidates.brand)
          .execute();
  const matched = [...new Set([...byLabel, ...byBrand].map((row) => row.id))];
  const randomLimit = candidates.total - matched.length;
  const random = await db
    .selectFrom((eb) =>
      eb
        .selectFrom("catalog_products as products")
        .select([
          "id",
          brandKey().as("brand_key"),
          sql<number>`row_number() over (partition by ${brandKey()} order by hashtextextended(products.id::text || ${viewer.seed}, 0), id)`.as(
            "place",
          ),
        ])
        .where(showable(viewer))
        .where(sql<boolean>`products.id <> all(${sql.val(matched)}::uuid[])`)
        .as("placed"),
    )
    .select("id")
    .orderBy("place")
    .orderBy(sql`hashtextextended(brand_key || place || ${viewer.seed}, 0)`)
    .orderBy("id")
    .limit(randomLimit)
    .execute();
  return { matched, random: random.map((row) => row.id) };
}

/**
 * Scores products for a viewer.
 *
 * @param db - The database.
 * @param viewer - The viewer.
 * @param productIds - The products to score.
 * @returns Each product with its features, by id.
 */
export async function scoreProducts(
  db: Db,
  viewer: Viewer,
  productIds: string[],
): Promise<Map<string, ScoredProduct>> {
  if (productIds.length === 0) return new Map();
  const { rows } = await sql<{
    id: string;
    brand_key: string;
    freshness: number;
    taste: number;
    category: boolean;
    styles: Record<string, number>;
    brand: number;
    seen: number;
  }>`
    select
      products.id,
      ${brandKey()} as brand_key,
      greatest(0, 1 - extract(epoch from now() - products.first_seen_at)::float8 / 86400 / ${sql.lit(weights.freshnessDays)}) as freshness,
      coalesce(label_match.taste, 0) as taste,
      coalesce(label_match.category, false) as category,
      coalesce(label_match.styles, '{}') as styles,
      coalesce(brand_match.score, 0) as brand,
      coalesce(seen.times, 0)::integer as seen
    from catalog_products as products
    left join (
      select
        product_labels.product_id,
        sum(${decayedScore()} * product_labels.weight) as taste,
        bool_or(labels.kind = 'category' and labels.id = any(${sql.val(viewer.topLabels)}::uuid[])) as category,
        jsonb_object_agg(labels.id, product_labels.weight) filter (where labels.kind = 'style') as styles
      from product_labels
      join labels on labels.id = product_labels.label_id
      left join user_taste on user_taste.user_id = ${viewer.id}
        and user_taste.dim = 'label'
        and user_taste.dim_id = labels.id::text
      where product_labels.product_id = any(${sql.val(productIds)}::uuid[])
      group by product_labels.product_id
    ) label_match on label_match.product_id = products.id
    left join (
      select user_taste.dim_id, ${decayedScore()} as score
      from user_taste
      where user_taste.user_id = ${viewer.id} and user_taste.dim = 'brand'
    ) brand_match on brand_match.dim_id = ${brandDimId(sql.ref("products.brand"))}
    left join (
      select product_id, count(distinct request_id) as times
      from impressions
      where user_id = ${viewer.id}
        and shown_at > now() - make_interval(days => ${sql.lit(weights.seenDays)})
      group by product_id
    ) seen on seen.product_id = products.id
    where products.id = any(${sql.val(productIds)}::uuid[])
  `.execute(db);
  return new Map(
    rows.map((row) => {
      const parts = {
        taste: row.taste,
        category: row.category ? 1 : 0,
        brand: row.brand,
        freshness: row.freshness,
        seen: row.seen,
      };
      const score = scoreOf(parts);
      return [
        row.id,
        {
          id: row.id,
          score,
          brandKey: row.brand_key,
          styles: row.styles,
          features: { ...parts, score },
        },
      ];
    }),
  );
}

/**
 * Ranks a viewer's feed. The same data gives the same order. Random products past the exploration
 * share fill what taste matches leave open, by score, then their random order.
 *
 * @param db - The database.
 * @param viewer - The viewer.
 * @returns Up to 300 product ids, in feed order.
 */
export async function rankFeed(db: Db, viewer: Viewer): Promise<string[]> {
  const { matched, random } = await findCandidates(db, viewer);
  const scored = await scoreProducts(db, viewer, [...matched, ...random]);
  const pick = (ids: string[]) =>
    ids.flatMap((id) => {
      const product = scored.get(id);
      return product ? [product] : [];
    });
  const fillers = pick(random.slice(candidates.random)).sort((a, b) => b.score - a.score);
  return rerank(
    pick(matched),
    fillers,
    pick(random.slice(0, candidates.random)),
    snapshotConfig.size,
  );
}

/** A stored ranking a viewer pages through. */
export interface Snapshot {
  id: string;
  productIds: string[];
  createdAt: Date;
}

const expired = () =>
  sql<boolean>`created_at <= now() - make_interval(mins => ${sql.lit(snapshotConfig.lifetimeMinutes)})`;

/**
 * Ranks the viewer's feed into a new snapshot and deletes their expired ones.
 *
 * @param db - The database.
 * @param viewer - The viewer.
 * @returns The snapshot.
 */
export async function createSnapshot(db: Db, viewer: Viewer): Promise<Snapshot> {
  const productIds = await rankFeed(db, viewer);
  await db.deleteFrom("feed_snapshots").where("user_id", "=", viewer.id).where(expired()).execute();
  const row = await db
    .insertInto("feed_snapshots")
    .values({ user_id: viewer.id, product_ids: productIds })
    .returning((eb) => ["id", eb.ref("created_at").$castTo<Date>().as("created_at")])
    .executeTakeFirstOrThrow();
  return { id: row.id, productIds, createdAt: row.created_at };
}

/**
 * Reads one of the viewer's snapshots.
 *
 * @param db - The database.
 * @param userId - The viewer.
 * @param snapshotId - The snapshot.
 * @returns The snapshot, or null when it has expired or isn't theirs.
 */
export async function findSnapshot(
  db: Db,
  userId: string,
  snapshotId: string,
): Promise<Snapshot | null> {
  const row = await db
    .selectFrom("feed_snapshots")
    .select((eb) => ["id", "product_ids", eb.ref("created_at").$castTo<Date>().as("created_at")])
    .where("id", "=", snapshotId)
    .where("user_id", "=", userId)
    .where(sql<boolean>`not (${expired()})`)
    .executeTakeFirst();
  return row ? { id: row.id, productIds: row.product_ids, createdAt: row.created_at } : null;
}

/**
 * Serves one page of a snapshot and logs its impressions. Products tagged, hidden, unlisted, sold
 * out, left without a photo or outside what the viewer browses since the ranking are skipped, and later
 * ones fill the page.
 *
 * @param db - The database.
 * @param viewer - The viewer.
 * @param snapshot - The viewer's snapshot.
 * @param offset - Where in the snapshot to start.
 * @param limit - Most cards to return.
 * @returns The cards, and the offset of the next page or null at the end.
 */
export async function servePage(
  db: Db,
  viewer: Viewer,
  snapshot: Snapshot,
  offset: number,
  limit: number,
): Promise<{ products: ProductCard[]; nextOffset: number | null }> {
  const remaining = snapshot.productIds.slice(offset);
  const rows = await db
    .selectFrom("catalog_products as products")
    .select(productCardColumns)
    .where(sql<boolean>`products.id = any(${sql.val(remaining)}::uuid[])`)
    .where(showable(viewer))
    .execute();
  const byId = new Map(rows.map((row) => [row.id, row]));
  const shown = snapshot.productIds.flatMap((id, index) => {
    const row = index < offset ? undefined : byId.get(id);
    return row ? [{ row, index }] : [];
  });
  const page = shown.slice(0, limit);

  const scored = await scoreProducts(
    db,
    viewer,
    page.map(({ row }) => row.id),
  );
  await recordServed(
    db,
    viewer.id,
    snapshot,
    page.flatMap(({ row, index }) => {
      const product = scored.get(row.id);
      return product ? [{ productId: row.id, rank: index + 1, features: product.features }] : [];
    }),
  );
  return {
    products: page.map(({ row }) => toProductCard(row, false)),
    nextOffset: shown[limit]?.index ?? null,
  };
}
