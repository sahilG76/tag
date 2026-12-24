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
} as const;
