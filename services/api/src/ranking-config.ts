/** Coefficients for the taste vector and Explore ranking (Tech Spec §6). */
export const rankingConfig = {
  taste: {
    /** Score each onboarding pick seeds. */
    seedScore: 1,
    /** `w_event` for each Tag event. */
    eventWeights: { board: 1, skip: 0.6, friendBoard: 0.8, untag: -0.5 },
    /** Share of `w_event` the product's brand gets. */
    brandFactor: 0.5,
    /** Days for a stored score to halve. */
    halfLifeDays: 45,
  },
  browseLean: {
    /** Extra weight on leaned departments before the first Tag. */
    boost: 0.25,
    /** Lifetime Tags that halve the boost. */
    fadeTags: 20,
  },
  candidates: {
    /** Products scored for one snapshot. */
    total: 1000,
    /** Of those, products from the viewer's top brands. */
    brand: 100,
    /** Of those, random products for exploration. More when taste matches too few. */
    random: 100,
    /** The viewer's strongest labels a product can match. */
    topLabels: 12,
    /** The viewer's strongest brands a product can match. */
    topBrands: 5,
    /** Most of the label matches, and of the random products, that can be one brand. */
    brandShare: 0.1,
  },
  score: {
    category: 0.3,
    brand: 0.4,
    freshness: 0.2,
    seen: 0.15,
    /** Days for freshness to fall from 1 to 0. */
    freshnessDays: 14,
    /** Days an impression counts as seen. */
    seenDays: 14,
  },
  rerank: {
    /** Weight of relevance against style diversity (MMR). */
    relevance: 0.7,
    /** Most products of one brand in any {@link brandWindow} cards. */
    brandLimit: 2,
    brandWindow: 10,
    /** One card in this many is an exploration product. */
    explorationEvery: 8,
  },
  search: {
    /** Most products of one brand in any {@link brandWindow} results sorted by relevance. */
    brandLimit: 3,
    brandWindow: 10,
  },
  snapshot: {
    size: 300,
    lifetimeMinutes: 30,
  },
} as const;
