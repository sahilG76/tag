import { describe, expect, it } from "vitest";
import { scoreOf } from "../src/explore.js";
import { type RankedProduct, rerank } from "../src/rerank.js";

const product = (id: string, score: number, brandKey = id, styles = {}): RankedProduct => ({
  id,
  score,
  brandKey,
  styles,
});

const many = (prefix: string, count: number, brands: number, styles = {}) =>
  Array.from({ length: count }, (_, i) =>
    product(`${prefix}${String(i).padStart(3, "0")}`, 1 - i / count, `b${i % brands}`, styles),
  );

describe("rerank", () => {
  it("orders by score, then id, when styles and brands don't matter", () => {
    const feed = rerank([product("c", 1), product("b", 1), product("a", 0.5)], [], [], 10);
    expect(feed).toEqual(["b", "c", "a"]);
  });

  it("puts a new style ahead of a slightly better match for one already shown", () => {
    const feed = rerank(
      [
        product("minimal-1", 1, "a", { minimal: 1 }),
        product("minimal-2", 0.95, "b", { minimal: 0.8 }),
        product("western", 0.8, "c", { western: 1 }),
        product("last", 0, "d", { minimal: 1 }),
      ],
      [],
      [],
      10,
    );
    expect(feed.slice(0, 3)).toEqual(["minimal-1", "western", "minimal-2"]);
  });

  it("keeps at most 2 of a brand in any 10 cards", () => {
    const ranked = [
      ...Array.from({ length: 20 }, (_, i) => product(`x${i}`, 10 - i / 100, "loud")),
      ...many("m", 100, 20),
    ];
    const brands = new Map(ranked.map((item) => [item.id, item.brandKey]));
    const feed = rerank(ranked, [], [], 60).map((id) => brands.get(id));
    for (let i = 0; i + 10 <= feed.length; i++) {
      const window = feed.slice(i, i + 10);
      for (const brand of window) {
        expect(window.filter((other) => other === brand).length).toBeLessThanOrEqual(2);
      }
    }
  });

  it("still fills the feed when one brand is all there is", () => {
    expect(rerank(many("m", 30, 1), [], [], 20)).toHaveLength(20);
  });

  it("puts exploration products in every eighth position, in their given order", () => {
    const feed = rerank(many("m", 60, 60), [], [product("z", 0), product("y", 0)], 24);
    expect(feed[7]).toBe("z");
    expect(feed[15]).toBe("y");
    expect(feed.filter((id) => !id.startsWith("m"))).toHaveLength(2);
  });

  it("falls back to exploration products when nothing matches taste", () => {
    expect(rerank([], [], [product("z", 0), product("y", 0)], 10)).toEqual(["z", "y"]);
  });
});

describe("rerank fillers", () => {
  it("uses fillers in their given order, after taste matches and before exploration", () => {
    const feed = rerank(
      many("m", 3, 3),
      Array.from({ length: 6 }, (_, i) => product(`f${i}`, 0)),
      [product("z", 0), product("y", 0)],
      11,
    );
    expect(feed).toEqual(["m000", "m001", "m002", "f0", "f1", "f2", "f3", "z", "f4", "f5", "y"]);
  });
});

describe("scoreOf", () => {
  const none = { taste: 0, category: 0, brand: 0, freshness: 0, seen: 0, lean: 1 };

  it("weighs each feature", () => {
    expect(scoreOf({ ...none, taste: 2 })).toBe(2);
    expect(scoreOf({ ...none, category: 1 })).toBe(0.3);
    expect(scoreOf({ ...none, brand: 2 })).toBe(0.8);
    expect(scoreOf({ ...none, freshness: 0.5 })).toBe(0.1);
    expect(scoreOf({ ...none, seen: 2 })).toBe(-0.3);
  });

  it("lifts a positive score by the lean and leaves a negative one alone", () => {
    expect(scoreOf({ ...none, taste: 2, lean: 1.25 })).toBe(2.5);
    expect(scoreOf({ ...none, seen: 2, lean: 1.25 })).toBe(-0.3);
  });
});
