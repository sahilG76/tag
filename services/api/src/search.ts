import { type Expression, type RawBuilder, sql } from "kysely";
import type { Db } from "./db.js";
import {
  type ProductCard,
  productCardColumns,
  taggedProductIds,
  toProductCard,
} from "./routes/product-card.js";

/** Departments a search can be narrowed to (Product Spec §4.5). */
export const searchDepartments = ["men", "women", "unisex"] as const;

/** A department search can be narrowed to. */
export type SearchDepartment = (typeof searchDepartments)[number];

/** How results are ordered. */
export const searchSorts = ["relevance", "price_asc", "price_desc", "newest"] as const;

/** How results are ordered. */
export type SearchSort = (typeof searchSorts)[number];

/** The Price presets on the Filters sheet, as inclusive ranges in cents. */
export const pricePresets = {
  under_50: { min: null, max: 4999 },
  "50_100": { min: 5000, max: 9999 },
  "100_200": { min: 10000, max: 19999 },
  "200_plus": { min: 20000, max: null },
} as const satisfies Record<string, { min: number | null; max: number | null }>;

/** A Price preset's name. */
export type PricePreset = keyof typeof pricePresets;

/** Longest normalized query stored for popular searches. */
export const MAX_STORED_QUERY_LENGTH = 60;

/** Searches a query needs over {@link POPULAR_WINDOW_DAYS} before it is suggested. */
export const MIN_POPULAR_SEARCHES = 3;

/** Days of searches counted for popular queries. */
export const POPULAR_WINDOW_DAYS = 30;

/** Most popular queries suggested. */
export const MAX_POPULAR_QUERIES = 8;

const POPULAR_CANDIDATES = 20;

const POPULAR_CHECKS_AT_ONCE = 4;

const TASTE_HALF_LIFE_DAYS = 45;

/** What narrows a search: the text and the Filters sheet. */
export interface SearchFilters {
  q: string;
  departments: SearchDepartment[];
  priceMin: number | null;
  priceMax: number | null;
}

/** One page of results. */
export interface SearchPage {
  products: ProductCard[];
  total: number;
}

/**
 * Normalizes a query the way popular searches are stored: trimmed, lowercased, inner whitespace
 * collapsed.
 *
 * @param q - The query as typed.
 * @returns The normalized query.
 */
export function normalizeQuery(q: string) {
  return q.trim().toLowerCase().replace(/\s+/g, " ");
}

const MAX_QUERY_WORDS = 8;

function queryWords(q: string) {
  return normalizeQuery(q).split(" ").filter(Boolean).slice(0, MAX_QUERY_WORDS);
}

function matchesWord(word: Expression<string> | RawBuilder<string>) {
  return sql<boolean>`(products.search @@ plainto_tsquery('english', ${word}) or ${word} <% products.search_text or numnode(plainto_tsquery('english', ${word})) = 0)`;
}

function hasSearchableWord(words: string[]) {
  return sql<boolean>`exists (select 1 from unnest(${sql.val(words)}::text[]) as query_word(word) where numnode(plainto_tsquery('english', query_word.word)) > 0)`;
}

function matchingProducts(db: Db, filters: SearchFilters) {
  return db
    .selectFrom("products")
    .where("products.listed", "=", true)
    .where(hasSearchableWord(queryWords(filters.q)))
    .where((eb) => eb.and(queryWords(filters.q).map((word) => matchesWord(sql.val(word)))))
    .$if(filters.departments.length > 0, (qb) =>
      qb.where(sql<boolean>`products.department && ${sql.val(filters.departments)}::text[]`),
    )
    .$if(filters.priceMin !== null, (qb) =>
      qb.where("products.price_cents", ">=", filters.priceMin as number),
    )
    .$if(filters.priceMax !== null, (qb) =>
      qb.where("products.price_cents", "<=", filters.priceMax as number),
    );
}

function relevance(q: string) {
  return sql<string>`round((ts_rank(products.search, websearch_to_tsquery('english', ${q})) + word_similarity(${q}, coalesce(products.search_text, '')))::numeric, 2)`;
}

function tasteScore(viewerId: string) {
  return sql<number>`coalesce((
    select sum(user_taste.score * power(0.5, extract(epoch from now() - user_taste.updated_at) / 86400 / ${TASTE_HALF_LIFE_DAYS}) * product_labels.weight)
    from product_labels
    join user_taste on user_taste.user_id = ${viewerId}
      and user_taste.dim = 'label'
      and user_taste.dim_id = product_labels.label_id::text
    where product_labels.product_id = products.id
  ), 0)`;
}

/**
 * Finds one page of listed products matching the query and filters (Tech Spec §5.6). Every word
 * of the query must match, through full-text search or through trigram similarity for typos, and at
 * least one must be searchable: a query of only stop words or punctuation matches nothing. Relevance is `ts_rank` plus
 * trigram similarity rounded to 2 decimals, with the viewer's decayed label taste breaking ties.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user, for `tagged` and the taste tie-break.
 * @param filters - The query and filters.
 * @param sort - The order.
 * @param page - How many to skip and how many to return.
 * @returns The page's product cards and the total across all pages.
 */
export async function searchProducts(
  db: Db,
  viewerId: string,
  filters: SearchFilters,
  sort: SearchSort,
  page: { offset: number; limit: number },
): Promise<SearchPage> {
  let query = matchingProducts(db, filters)
    .select(productCardColumns.map((column) => `products.${column}` as const))
    .select(sql<string>`count(*) over ()`.as("total"));
  if (sort === "relevance") {
    query = query
      .orderBy(relevance(filters.q), "desc")
      .orderBy(tasteScore(viewerId), "desc")
      .orderBy("products.id");
  } else if (sort === "newest") {
    query = query.orderBy("products.first_seen_at", "desc").orderBy("products.id", "desc");
  } else {
    query = query
      .orderBy(
        "products.price_cents",
        sort === "price_asc" ? (ob) => ob.asc().nullsLast() : (ob) => ob.desc().nullsLast(),
      )
      .orderBy("products.id");
  }
  const rows = await query.offset(page.offset).limit(page.limit).execute();
  const tagged = await taggedProductIds(
    db,
    viewerId,
    rows.map((row) => row.id),
  );
  return {
    products: rows.map((row) => toProductCard(row, tagged.has(row.id))),
    total: rows.length > 0 ? Number(rows[0]?.total) : await countProducts(db, filters),
  };
}

/**
 * Counts listed products matching the query and filters, for "Show N results".
 *
 * @param db - The database.
 * @param filters - The query and filters, as for {@link searchProducts}.
 * @returns The number of matching products.
 */
export async function countProducts(db: Db, filters: SearchFilters) {
  const row = await matchingProducts(db, filters)
    .select((eb) => eb.fn.countAll<string>().as("count"))
    .executeTakeFirstOrThrow();
  return Number(row.count);
}

/**
 * Counts one search of a query for popular searches, when its normalized form fits in
 * {@link MAX_STORED_QUERY_LENGTH} characters. Stores no user id.
 *
 * @param db - The database.
 * @param q - The query as typed.
 */
export async function recordSearch(db: Db, q: string) {
  const query = normalizeQuery(q);
  if (query.length === 0 || query.length > MAX_STORED_QUERY_LENGTH) return;
  await db
    .insertInto("search_queries")
    .values({ query, day: sql<Date>`date_trunc('day', now(), 'UTC')` })
    .onConflict((oc) =>
      oc
        .columns(["query", "day"])
        .doUpdateSet((eb) => ({ searches: eb("search_queries.searches", "+", 1) })),
    )
    .execute();
}

/**
 * Lists the visible style labels, by name, for Search before searching.
 *
 * @param db - The database.
 * @returns The labels' ids and names.
 */
export function visibleStyles(db: Db) {
  return db
    .selectFrom("labels")
    .select(["id", "name"])
    .where("kind", "=", "style")
    .where("status", "=", "visible")
    .orderBy("name")
    .orderBy("id")
    .execute();
}

/**
 * Lists the most searched queries of the last {@link POPULAR_WINDOW_DAYS} days that were searched
 * at least {@link MIN_POPULAR_SEARCHES} times and aren't a visible style's name, keeping those of the
 * 20 most searched that still match a listed product.
 *
 * @param db - The database.
 * @returns Up to {@link MAX_POPULAR_QUERIES} normalized queries, most searched first.
 */
export async function popularQueries(db: Db) {
  const rows = await db
    .selectFrom((eb) =>
      eb
        .selectFrom("search_queries")
        .select(["query", (e) => e.fn.sum<string>("searches").as("searches")])
        .where(
          "day",
          ">=",
          sql<Date>`date_trunc('day', now(), 'UTC') - make_interval(days => ${POPULAR_WINDOW_DAYS - 1})`,
        )
        .groupBy("query")
        .having((e) => e.fn.sum("searches"), ">=", MIN_POPULAR_SEARCHES)
        .as("popular"),
    )
    .select("popular.query")
    .where((eb) =>
      eb.not(
        eb.exists(
          eb
            .selectFrom("labels")
            .select(sql.lit(1).as("one"))
            .where("labels.kind", "=", "style")
            .where("labels.status", "=", "visible")
            .where(sql<boolean>`lower(labels.name) = popular.query`),
        ),
      ),
    )
    .orderBy("popular.searches", "desc")
    .orderBy("popular.query")
    .limit(POPULAR_CANDIDATES)
    .execute();
  const hasResults = async (query: string) =>
    (await matchingProducts(db, { q: query, departments: [], priceMin: null, priceMax: null })
      .select(sql.lit(1).as("one"))
      .limit(1)
      .executeTakeFirst()) !== undefined;
  const popular: string[] = [];
  for (let start = 0; start < rows.length && popular.length < MAX_POPULAR_QUERIES; ) {
    const batch = rows.slice(start, start + POPULAR_CHECKS_AT_ONCE).map((row) => row.query);
    start += batch.length;
    const matched = await Promise.all(batch.map(hasResults));
    popular.push(...batch.filter((_, index) => matched[index]));
  }
  return popular.slice(0, MAX_POPULAR_QUERIES);
}
