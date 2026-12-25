import { describe, expect, it } from "vitest";
import { spreadBrands } from "../src/brand-spread.js";

const items = (brands: string) => [...brands].map((brandKey, id) => ({ id, brandKey }));
const rule = { limit: 3, window: 10 };
const ids = (list: { id: number }[]) => list.map((item) => item.id);

describe("spreadBrands", () => {
  it("moves the extra products of a brand later and keeps every one", () => {
    const list = items("aaaaaabcdefghijk");
    const spread = spreadBrands(list, { ...rule, size: list.length });
    expect(spread.map((item) => item.brandKey).join("")).toBe("aaabcdefghaaaijk");
  });

  it("keeps the given order when nothing breaks the limit or only one brand is left", () => {
    for (const brands of ["abcabcabc", "aaaaaaaaaaaa"]) {
      const list = items(brands);
      expect(spreadBrands(list, { ...rule, size: 20 })).toEqual(list);
    }
  });

  it("starts the same for any size, from only each brand's first items", () => {
    const list = items("aaaaabaaaacaaabbbbbcccdaaaaaeeeaaafaaaag");
    const whole = ids(spreadBrands(list, { ...rule, size: list.length }));
    for (let size = 1; size <= list.length; size++) {
      const taken = new Map<string, number>();
      const enough = list.filter(({ brandKey }) => {
        taken.set(brandKey, (taken.get(brandKey) ?? 0) + 1);
        return (taken.get(brandKey) as number) <= size;
      });
      expect(ids(spreadBrands(enough, { ...rule, size }))).toEqual(whole.slice(0, size));
    }
  });
});
