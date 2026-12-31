import { type Expression, type QueryCreator, type RawBuilder, sql } from "kysely";
import { spreadBrands } from "./brand-spread.js";
import type { Database, Db } from "./db.js";
import { rankingConfig } from "./ranking-config.js";
import {
  isShowable,
  type ProductCard,
  productCardColumns,
  taggedProductIds,
  toProductCard,
} from "./routes/product-card.js";
import { type CatalogWords, foldedName, foldName } from "./spelling.js";
import { brandKey, decayedScore } from "./taste.js";

/** Departments a search can be narrowed to (Product Spec §4.5). */
export const searchDepartments = ["men", "women", "unisex"] as const;

/** A department search can be narrowed to. */
export type SearchDepartment = (typeof searchDepartments)[number];

/** Colors a search can be narrowed to: the ones the pipeline gives products (`colors.COLORS`). */
export const searchColors = [
  "black",
  "white",
  "gray",
  "beige",
  "brown",
  "red",
  "pink",
  "orange",
  "yellow",
  "green",
  "blue",
  "purple",
  "multicolor",
] as const;

/** A color search can be narrowed to. */
export type SearchColor = (typeof searchColors)[number];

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

/** What narrows a search: the text and the Filters sheet. */
export interface SearchFilters {
  q: string;
  departments: SearchDepartment[];
  colors: SearchColor[];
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

/** Products that must have a word for search to match only that word, without lookalikes. */
export const MIN_EXACT_MATCHES = 5;

const FILTER_CURRENCY = "USD";

/**
 * Splits a query into its normalized words, at most {@link MAX_QUERY_WORDS}.
 *
 * @param q - The query as typed.
 * @returns The words.
 */
export function queryWords(q: string) {
  return normalizeQuery(q).split(" ").filter(Boolean).slice(0, MAX_QUERY_WORDS);
}

function matchesText(word: Expression<string> | RawBuilder<string>) {
  return sql<boolean>`products.search @@ plainto_tsquery('english', ${word})`;
}

const indexedSearchText = sql<string>`products.search_text`;

const unindexedSearchText = sql<string>`coalesce(products.search_text, '')`;

function matchesWord(
  word: Expression<string> | RawBuilder<string>,
  searchText: RawBuilder<string> = indexedSearchText,
) {
  return sql<boolean>`(${matchesText(word)} or ${word} <% ${searchText} or numnode(plainto_tsquery('english', ${word})) = 0)`;
}

function hasSearchableWord(words: string[]) {
  return sql<boolean>`exists (select 1 from unnest(${sql.val(words)}::text[]) as query_word(word) where numnode(plainto_tsquery('english', query_word.word)) > 0)`;
}

/**
 * Finds the words of a query that also match lookalike words, for typos: the ones fewer than
 * {@link MIN_EXACT_MATCHES} products have, whatever the filters.
 */
async function findRareWords(db: Db, q: string): Promise<ReadonlySet<string>> {
  const words = [...new Set(queryWords(q))];
  if (words.length === 0) return new Set();
  const { rows } = await sql<{ word: string }>`${sql.join(
    words.map((item) => {
      const word = sql.val(item);
      return sql`
        select ${word}::text as word
        where (
          select count(*) from (
            select 1 from catalog_products as products where ${isShowable()} and ${matchesText(word)}
            limit ${sql.lit(MIN_EXACT_MATCHES)}
          ) as exact
        ) < ${sql.lit(MIN_EXACT_MATCHES)}
      `;
    }),
    sql` union all `,
  )}`.execute(db);
  return new Set(rows.map((row) => row.word));
}

function matchingProducts(
  db: QueryCreator<Database>,
  filters: SearchFilters,
  rareWords: ReadonlySet<string>,
) {
  const words = queryWords(filters.q);
  const exactWordNarrows = words.some((word) => !rareWords.has(word));
  const searchText = exactWordNarrows ? unindexedSearchText : indexedSearchText;
  const matches = (word: string) =>
    rareWords.has(word) ? matchesWord(sql.val(word), searchText) : matchesText(sql.val(word));
  return db
    .selectFrom("catalog_products as products")
    .where(isShowable())
    .where(hasSearchableWord(words))
    .where((eb) => eb.and(words.map(matches)))
    .$if(filters.departments.length > 0, (qb) =>
      qb.where(sql<boolean>`products.department && ${sql.val(filters.departments)}::text[]`),
    )
    .$if(filters.colors.length > 0, (qb) =>
      qb.where(sql<boolean>`products.colors && ${sql.val(filters.colors)}::text[]`),
    )
    .$if(filters.priceMin !== null, (qb) =>
      qb.where("products.price_cents", ">=", filters.priceMin as number),
    )
    .$if(filters.priceMax !== null, (qb) =>
      qb.where("products.price_cents", "<=", filters.priceMax as number),
    )
    .$if(filters.priceMin !== null || filters.priceMax !== null, (qb) =>
      qb.where("products.currency", "=", FILTER_CURRENCY),
    );
}

function relevance(q: string) {
  return sql<string>`round((ts_rank(products.search, websearch_to_tsquery('english', ${q})) + word_similarity(${q}, coalesce(products.search_text, '')))::numeric, 2)`;
}

function tasteScore(viewerId: string) {
  return sql<number>`case when products.label_ids = '{}' then 0 else coalesce((
    select sum(${decayedScore()} * product_labels.weight)
    from product_labels
    join user_taste on user_taste.user_id = ${viewerId}
      and user_taste.dim = 'label'
      and user_taste.dim_id = product_labels.label_id::text
    where product_labels.product_id = products.id
  ), 0) end`;
}

/**
 * Finds one page of listed, available products with a photo matching the query and filters (Tech
 * Spec §5.6). Every word of the query must match through full-text search. A word fewer than
 * {@link MIN_EXACT_MATCHES} products have may also match through trigram similarity, for typos. At
 * least one must be searchable: a query of only stop words or punctuation matches nothing. A price
 * filter leaves out products not priced in US dollars. Relevance is `ts_rank` plus
 * trigram similarity rounded to 2 decimals, with the viewer's decayed label taste breaking ties.
 * That order then has at most 3 products of one brand in any 10 while other brands match. Products of
 * a brand or store the query names don't count toward that.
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
  const rareWords = await findRareWords(db, filters.q);
  const { rows, total } =
    sort === "relevance"
      ? await relevantPage(db, viewerId, filters, rareWords, page)
      : await sortedPage(db, filters, rareWords, sort, page);
  const tagged = await taggedProductIds(
    db,
    viewerId,
    rows.map((row) => row.id),
  );
  return { products: rows.map((row) => toProductCard(row, tagged.has(row.id))), total };
}

function foldedPhrases(q: string) {
  const words = queryWords(q).map((word) => foldName(word));
  const phrases = words.flatMap((_, start) =>
    words.slice(start).map((_, length) => words.slice(start, start + length + 1).join("")),
  );
  return [...new Set(phrases)].filter(Boolean);
}

async function relevantPage(
  db: Db,
  viewerId: string,
  filters: SearchFilters,
  rareWords: ReadonlySet<string>,
  page: { offset: number; limit: number },
) {
  const end = page.offset + page.limit;
  const ranked = await db
    .with("matches", (cte) =>
      matchingProducts(cte, filters, rareWords).select([
        "products.id",
        "products.brand",
        "products.store_name",
        brandKey().as("brandKey"),
        relevance(filters.q).as("relevance"),
        tasteScore(viewerId).as("taste"),
      ]),
    )
    .with("names", (cte) =>
      cte
        .selectFrom("matches")
        .select("brand as name")
        .where("brand", "is not", null)
        .union(cte.selectFrom("matches").select("store_name as name")),
    )
    .with("named", (cte) =>
      cte
        .selectFrom("names")
        .select("name")
        .where(
          sql<boolean>`${foldedName(sql.ref("name"))} = any(${sql.val(foldedPhrases(filters.q))}::text[])`,
        ),
    )
    .with("ranked", (cte) =>
      cte
        .selectFrom("matches")
        .selectAll()
        .select(
          sql<boolean>`(coalesce(brand, '') in (select name from named) or store_name in (select name from named))`.as(
            "exempt",
          ),
        ),
    )
    .selectFrom((eb) =>
      eb
        .selectFrom("ranked")
        .selectAll()
        .select([
          sql<string>`count(*) over ()`.as("total"),
          sql<number>`row_number() over (partition by "brandKey", exempt order by relevance desc, taste desc, id)`.as(
            "place",
          ),
        ])
        .as("placed"),
    )
    .select(["id", "brandKey", "exempt", "total"])
    .where("place", "<=", end)
    .orderBy("relevance", "desc")
    .orderBy("taste", "desc")
    .orderBy("id")
    .execute();
  const { brandLimit: limit, brandWindow: window } = rankingConfig.search;
  const ordered = spreadBrands(ranked, { limit, window, size: end });
  const ids = ordered.slice(page.offset, end).map((row) => row.id);
  const cards =
    ids.length === 0
      ? []
      : await db
          .selectFrom("catalog_products as products")
          .select(productCardColumns)
          .where("id", "in", ids)
          .execute();
  const byId = new Map(cards.map((card) => [card.id, card]));
  return {
    rows: ids.flatMap((id) => byId.get(id) ?? []),
    total: Number(ranked[0]?.total ?? 0),
  };
}

async function sortedPage(
  db: Db,
  filters: SearchFilters,
  rareWords: ReadonlySet<string>,
  sort: Exclude<SearchSort, "relevance">,
  page: { offset: number; limit: number },
) {
  let query = matchingProducts(db, filters, rareWords)
    .select(productCardColumns.map((column) => `products.${column}` as const))
    .select(sql<string>`count(*) over ()`.as("total"));
  if (sort === "newest") {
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
  return {
    rows,
    total: rows.length > 0 ? Number(rows[0]?.total) : await countMatching(db, filters, rareWords),
  };
}

async function countMatching(db: Db, filters: SearchFilters, rareWords: ReadonlySet<string>) {
  const row = await matchingProducts(db, filters, rareWords)
    .select((eb) => eb.fn.countAll<string>().as("count"))
    .executeTakeFirstOrThrow();
  return Number(row.count);
}

/**
 * Counts the products {@link searchProducts} finds for the query and filters, for "Show N results".
 *
 * @param db - The database.
 * @param filters - The query and filters, as for {@link searchProducts}.
 * @returns The number of matching products.
 */
export async function countProducts(db: Db, filters: SearchFilters) {
  return countMatching(db, filters, await findRareWords(db, filters.q));
}

/**
 * Corrects the misspelled words of a query to the closest catalog words. A word of a listed product
 * is never changed, and neither is a brand name.
 *
 * @param db - The database.
 * @param words - The catalog's words.
 * @param q - The query as typed.
 * @param match - What counts as a match: `search` for what search itself finds, typos included and
 * only products it can show, or `text` for full-text matches in any listed product, to find the
 * correct spelling of a typo search tolerates.
 * @returns The corrected query, normalized, or null when no word changes.
 */
export async function correctQuery(
  db: Db,
  words: CatalogWords,
  q: string,
  match: "search" | "text",
): Promise<string | null> {
  const typed = queryWords(q);
  if (typed.length === 0) return null;
  const known = (word: RawBuilder<string>) =>
    match === "search"
      ? sql`${isShowable()} and ${matchesWord(word)}`
      : sql`products.listed and ${matchesText(word)}`;
  const { rows } = await sql<{ word: string }>`${sql.join(
    [...new Set(typed)].map((item) => {
      const word = sql.val(item);
      return sql`
        select ${word}::text as word
        where numnode(plainto_tsquery('english', ${word})) > 0
          and not exists (select 1 from catalog_products as products where ${known(word)})
      `;
    }),
    sql` union all `,
  )}`.execute(db);
  if (rows.length === 0) return null;
  const unknown = new Set(rows.map((row) => row.word));
  const list = await words.get();
  const corrected = typed
    .map((item) =>
      unknown.has(item)
        ? item.replace(/\p{L}+/gu, (letters) => list.closest(letters) ?? letters)
        : item,
    )
    .join(" ");
  return corrected === typed.join(" ") ? null : corrected;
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
 * 20 most searched that still match a product search can show.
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
    (await matchingProducts(
      db,
      { q: query, departments: [], colors: [], priceMin: null, priceMax: null },
      await findRareWords(db, query),
    )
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
