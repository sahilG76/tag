import { describe, expect, it, vi } from "vitest";
import { CatalogWords, foldName, WordList } from "../src/spelling.js";

const counts = new Map(
  Object.entries({
    hoodie: 900,
    hooded: 40,
    hood: 12,
    shirt: 1200,
    shirts: 80,
    short: 60,
    shorts: 700,
    skirt: 300,
    skort: 40,
    sweater: 400,
    sweat: 50,
    sweatshirt: 90,
    jeans: 500,
    jean: 40,
    jacket: 450,
    racket: 3,
    dress: 800,
    dresses: 30,
    press: 5,
    leggings: 600,
    legging: 90,
    cardigan: 120,
    sneakers: 210,
    sneaker: 90,
    sandals: 80,
    sandal: 40,
    trousers: 160,
    blazer: 140,
    bikini: 90,
    beanie: 60,
    necklace: 70,
    bracelet: 60,
    leather: 200,
    corduroy: 40,
    turtleneck: 60,
    swimsuit: 50,
    joggers: 260,
    cashmere: 70,
    boots: 150,
    boot: 60,
    black: 2000,
    linen: 300,
    gymshark: 1000,
    maroon: 9,
    marron: 4,
    nice: 2,
    bike: 6,
  }),
);
const list = new WordList(counts, new Set(["lune", "maren"]), new Map([["jcrew", "j.crew"]]));

const typos = {
  hoddie: "hoodie",
  hoodei: "hoodie",
  shrt: "shirt",
  shrit: "shirt",
  sweatre: "sweater",
  swaeter: "sweater",
  jeens: "jeans",
  jaens: "jeans",
  jaket: "jacket",
  jackt: "jacket",
  dresss: "dress",
  derss: "dress",
  leggins: "leggings",
  legings: "leggings",
  gymshrk: "gymshark",
  gymshrak: "gymshark",
  cardigen: "cardigan",
  cardagin: "cardigan",
  sneekers: "sneakers",
  snekers: "sneakers",
  sandels: "sandals",
  trowsers: "trousers",
  skrit: "skirt",
  blazr: "blazer",
  bikni: "bikini",
  beenie: "beanie",
  neckalce: "necklace",
  braclet: "bracelet",
  lether: "leather",
  corderoy: "corduroy",
  turtelneck: "turtleneck",
  swimsiut: "swimsuit",
  joggrs: "joggers",
  cashmeer: "cashmere",
  bootz: "boots",
};

describe("WordList", () => {
  it.each(Object.entries(typos))("corrects %s to %s", (typo, word) => {
    const found = list.closest(typo);
    expect([word, `${word}s`, word.replace(/s$/, "")]).toContain(found);
  });

  it("never changes a catalog word, a brand name or a short word", () => {
    for (const word of [...counts.keys(), "lune", "maren", "tee", "hat"]) {
      expect(list.closest(word)).toBeNull();
    }
  });

  it("gives up when nothing is close enough", () => {
    for (const word of ["asdfgh", "qwerty", "zzqx", "nike", "patagonia"]) {
      expect(list.closest(word)).toBeNull();
    }
  });

  it("prefers the word more products have when two are equally close", () => {
    const tied = (blouse: number, blousy: number) =>
      new WordList(
        new Map([
          ["bcde", blouse],
          ["bcdf", blousy],
        ]),
        new Set(),
        new Map(),
      );
    expect(tied(2, 1).closest("bcdg")).toBe("bcde");
    expect(tied(1, 2).closest("bcdg")).toBe("bcdf");
  });

  it("finds a brand written as one word", () => {
    expect(foldName("J.Crew")).toBe("jcrew");
    expect(foldName("Stüssy")).toBe("stussy");
    expect(list.closest("jcrew")).toBe("j.crew");
  });
});

describe("CatalogWords", () => {
  it("loads once, then again in the background once old, keeping the list if that fails", async () => {
    vi.useFakeTimers();
    const errors = vi.spyOn(console, "error").mockImplementation(() => {});
    const load = vi.fn(async () => list);
    const words = new CatalogWords(load, 1000);
    await Promise.all([words.get(), words.get()]);
    expect(load).toHaveBeenCalledTimes(1);
    vi.advanceTimersByTime(1000);
    load.mockRejectedValueOnce(new Error("down"));
    expect(await words.get()).toBe(list);
    await vi.waitFor(() =>
      expect(errors).toHaveBeenCalledWith("word list refresh failed", "Error"),
    );
    expect(await words.get()).toBe(list);
    expect(load).toHaveBeenCalledTimes(3);
    errors.mockRestore();
    vi.useRealTimers();
  });
});
