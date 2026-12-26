import { z } from "@hono/zod-openapi";
import type { Auth } from "../auth/auth.js";
import type { Db } from "../db.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import { DailyKeySet, type FixedWindowLimiter } from "../rate-limit.js";
import {
  correctQuery,
  countProducts,
  normalizeQuery,
  type PricePreset,
  popularQueries,
  pricePresets,
  recordSearch,
  type SearchColor,
  type SearchDepartment,
  type SearchFilters,
  searchColors,
  searchDepartments,
  searchProducts,
  searchSorts,
  visibleStyles,
} from "../search.js";
import { CatalogWords, loadWordList } from "../spelling.js";
import {
  createRouter,
  defineRoute,
  RateLimitedSchema,
  sessionResponses,
  sessionSecurity,
} from "./define-route.js";
import { ProductCardSchema } from "./product-card.js";

const WORD_LIST_LIFETIME_MS = 10 * 60_000;
const DEFAULT_PAGE_SIZE = 24;
const MAX_PAGE_SIZE = 50;
const MAX_OFFSET = 9999;
const MAX_COUNTED_SEARCHES_PER_DAY = 100_000;

function listOf(values: readonly string[]) {
  return new RegExp(`^(${values.join("|")})(,(${values.join("|")}))*$`);
}

const filterShape = {
  q: z
    .string()
    .trim()
    .min(1)
    .max(100)
    .openapi({ description: "The search text.", example: "linen shirt" }),
  dept: z
    .string()
    .regex(listOf(searchDepartments))
    .optional()
    .openapi({
      description: `Departments to include, comma-separated: any of ${searchDepartments.join(", ")}. Missing means all.`,
      example: "men,unisex",
    }),
  color: z
    .string()
    .regex(listOf(searchColors))
    .optional()
    .openapi({
      description: `Colors to include, comma-separated: any of ${searchColors.join(", ")}. Matches the product's color as shown, or its in-stock colors when the store doesn't say which is shown; products whose color isn't known never match. Missing means all.`,
      example: "black,gray",
    }),
  price: z
    .enum(Object.keys(pricePresets) as [PricePreset, ...PricePreset[]])
    .optional()
    .openapi({
      description:
        "A Price preset: under $50, $50–$100, $100–$200 or $200 and up. Not with `price_min` or `price_max`.",
    }),
  price_min: z.coerce
    .number()
    .int()
    .min(0)
    .optional()
    .openapi({ description: "Lowest price in cents, inclusive.", example: 5000 }),
  price_max: z.coerce
    .number()
    .int()
    .min(0)
    .optional()
    .openapi({ description: "Highest price in cents, inclusive.", example: 10000 }),
};

type FilterQuery = z.infer<z.ZodObject<typeof filterShape>>;

function checkPrice(query: FilterQuery, ctx: z.RefinementCtx) {
  if (query.price && (query.price_min !== undefined || query.price_max !== undefined)) {
    ctx.addIssue({
      code: "custom",
      path: ["price"],
      message: "Use a preset or a min–max range, not both",
    });
  }
  if (
    query.price_min !== undefined &&
    query.price_max !== undefined &&
    query.price_min > query.price_max
  ) {
    ctx.addIssue({ code: "custom", path: ["price_min"], message: "price_min is above price_max" });
  }
}

const FilterQuerySchema = z.object(filterShape).superRefine(checkPrice);

const SearchQuerySchema = z
  .object({
    ...filterShape,
    sort: z.enum(searchSorts).default("relevance").openapi({
      description:
        "`relevance` (best match, the viewer's taste breaking ties), `price_asc`, `price_desc` or `newest`.",
    }),
    cursor: z
      .string()
      .regex(new RegExp(`^[0-9]{1,${String(MAX_OFFSET).length}}$`))
      .optional()
      .openapi({ description: "`nextCursor` from the previous page. Missing for the first page." }),
    limit: z.coerce
      .number()
      .int()
      .min(1)
      .max(MAX_PAGE_SIZE)
      .default(DEFAULT_PAGE_SIZE)
      .openapi({ description: "Products per page." }),
  })
  .superRefine(checkPrice);

const SearchResultsSchema = z
  .object({
    products: z.array(ProductCardSchema),
    total: z
      .number()
      .int()
      .openapi({ description: "Matching products across all pages, for \"N results for 'x'\"." }),
    nextCursor: z
      .string()
      .nullable()
      .openapi({ description: "Pass as `cursor` for the next page; null on the last page." }),
  })
  .openapi("SearchResults");

const SearchCountSchema = z
  .object({
    count: z.number().int().openapi({ description: "Matching products.", example: 128 }),
  })
  .openapi("SearchCount");

const SearchSuggestionsSchema = z
  .object({
    styles: z
      .array(z.object({ id: z.uuid(), name: z.string().openapi({ example: "Minimal" }) }))
      .openapi({ description: "Visible style labels, by name." }),
    popular: z.array(z.string()).openapi({
      description: "Popular recent searches, most searched first, normalized to lowercase.",
      example: ["linen shirt", "loafers"],
    }),
  })
  .openapi("SearchSuggestions");

const rateLimitedResponse = {
  429: {
    description: "Too many searches: wait `retryAfter` seconds.",
    content: { "application/json": { schema: RateLimitedSchema } },
  },
} as const;

const searchRoute = defineRoute({
  method: "get",
  path: "/search",
  operationId: "searchProducts",
  tags: ["search"],
  summary: "Search products",
  description:
    "Listed products whose title, brand, store, type or style and category names match `q`, tolerating typos. Rate-limited per user, shared with `GET /v1/search/count`.",
  security: sessionSecurity,
  request: { query: SearchQuerySchema },
  responses: {
    200: {
      description: "One page of results.",
      content: { "application/json": { schema: SearchResultsSchema } },
    },
    ...sessionResponses,
    ...rateLimitedResponse,
  },
});

const searchCountRoute = defineRoute({
  method: "get",
  path: "/search/count",
  operationId: "countSearchResults",
  tags: ["search"],
  summary: "Count search results",
  description:
    'The live "Show N results" on the Filters sheet: the `total` `GET /v1/search` would give with the same filters.',
  security: sessionSecurity,
  request: { query: FilterQuerySchema },
  responses: {
    200: {
      description: "The number of matching products.",
      content: { "application/json": { schema: SearchCountSchema } },
    },
    ...sessionResponses,
    ...rateLimitedResponse,
  },
});

const searchSuggestionsRoute = defineRoute({
  method: "get",
  path: "/search/suggestions",
  operationId: "getSearchSuggestions",
  tags: ["search"],
  summary: "Suggestions for Search before searching",
  description:
    "Visible style names, then popular searches that still have results. Recent searches stay on the device. Rate-limited per user.",
  security: sessionSecurity,
  responses: {
    200: {
      description: "The suggestions.",
      content: { "application/json": { schema: SearchSuggestionsSchema } },
    },
    ...sessionResponses,
    429: {
      description: "Too many requests: wait `retryAfter` seconds.",
      content: { "application/json": { schema: RateLimitedSchema } },
    },
  },
});

type SearchQuery = z.infer<typeof SearchQuerySchema>;

function toFilters(query: FilterQuery): SearchFilters {
  const range = query.price
    ? pricePresets[query.price]
    : { min: query.price_min ?? null, max: query.price_max ?? null };
  const departments = query.dept
    ? [...new Set(query.dept.split(",") as SearchDepartment[])].sort()
    : [];
  const colors = query.color ? [...new Set(query.color.split(",") as SearchColor[])].sort() : [];
  return { q: query.q, departments, colors, priceMin: range.min, priceMax: range.max };
}

/**
 * The cursor for the page after one, or null on the last page and once the next page would start
 * past the deepest offset a cursor can hold.
 *
 * @param offset - Where this page started.
 * @param returned - How many products this page has.
 * @param total - Matching products across all pages.
 * @returns The next page's cursor, or null.
 */
export function nextCursor(offset: number, returned: number, total: number) {
  const next = offset + returned;
  return returned > 0 && next < total && next <= MAX_OFFSET ? String(next) : null;
}

function isPlainSearch(query: SearchQuery) {
  return (
    query.sort === "relevance" &&
    query.dept === undefined &&
    query.color === undefined &&
    query.price === undefined &&
    query.price_min === undefined &&
    query.price_max === undefined
  );
}

/** What the search routes are built from. */
export interface SearchRoutesDeps {
  db: Db;
  auth: Auth;
  /** Limits searches and counts together, keyed by user id. */
  limiter: FixedWindowLimiter;
  /** Limits suggestions, keyed by user id. */
  suggestionsLimiter: FixedWindowLimiter;
}

/**
 * Routes for `GET /v1/search`, `GET /v1/search/count` and `GET /v1/search/suggestions` (Tech Spec
 * §5.6). All need a session.
 *
 * Popular searches count each user at most once per normalized query per UTC day, and only plain
 * searches: the first page, no filters, the default sort.
 *
 * @param deps - The database, the Better Auth instance and the rate limiters.
 * @returns A router to mount under `/v1`.
 */
export function searchRoutes({ db, auth, limiter, suggestionsLimiter }: SearchRoutesDeps) {
  const counted = new DailyKeySet(MAX_COUNTED_SEARCHES_PER_DAY);
  const words = new CatalogWords(() => loadWordList(db), WORD_LIST_LIFETIME_MS);
  const router = createRouter<SessionEnv>();
  router.use("/search", requireSession(auth));
  router.use("/search/*", requireSession(auth));

  return router
    .openapi(searchRoute, async (c) => {
      const userId = c.get("user").id;
      const limit = limiter.take(userId);
      if (!limit.ok) {
        c.header("Retry-After", String(limit.retryAfterSeconds));
        return c.json({ error: "rate_limited" as const, retryAfter: limit.retryAfterSeconds }, 429);
      }
      const query = c.req.valid("query");
      const filters = toFilters(query);
      const offset = query.cursor ? Number(query.cursor) : 0;

      const find = (q: string) =>
        searchProducts(db, userId, { ...filters, q }, query.sort, { offset, limit: query.limit });
      let q = filters.q;
      let page = await find(q);
      if (page.total === 0) {
        q = (await correctQuery(db, words, q, "search")) ?? q;
        if (q !== filters.q) page = await find(q);
      }
      if (
        offset === 0 &&
        page.total > 0 &&
        isPlainSearch(query) &&
        counted.add(`${userId} ${normalizeQuery(filters.q)}`)
      ) {
        const spelled = (await correctQuery(db, words, q, "text")) ?? q;
        if (
          normalizeQuery(spelled) === normalizeQuery(filters.q) ||
          counted.add(`${userId} ${normalizeQuery(spelled)}`)
        ) {
          await recordSearch(db, spelled);
        }
      }
      return c.json(
        {
          products: page.products,
          total: page.total,
          nextCursor: nextCursor(offset, page.products.length, page.total),
        },
        200,
      );
    })
    .openapi(searchCountRoute, async (c) => {
      const limit = limiter.take(c.get("user").id);
      if (!limit.ok) {
        c.header("Retry-After", String(limit.retryAfterSeconds));
        return c.json({ error: "rate_limited" as const, retryAfter: limit.retryAfterSeconds }, 429);
      }
      const filters = toFilters(c.req.valid("query"));
      const count = await countProducts(db, filters);
      const corrected = count === 0 ? await correctQuery(db, words, filters.q, "search") : null;
      return c.json(
        { count: corrected ? await countProducts(db, { ...filters, q: corrected }) : count },
        200,
      );
    })
    .openapi(searchSuggestionsRoute, async (c) => {
      const limit = suggestionsLimiter.take(c.get("user").id);
      if (!limit.ok) {
        c.header("Retry-After", String(limit.retryAfterSeconds));
        return c.json({ error: "rate_limited" as const, retryAfter: limit.retryAfterSeconds }, 429);
      }
      const [styles, popular] = await Promise.all([visibleStyles(db), popularQueries(db)]);
      return c.json({ styles, popular }, 200);
    });
}
