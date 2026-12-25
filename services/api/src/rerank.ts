import { rankingConfig } from "./ranking-config.js";

const { relevance, brandLimit, brandWindow, explorationEvery } = rankingConfig.rerank;

/** A scored product, as the re-rank needs it. */
export interface RankedProduct {
  id: string;
  score: number;
  /** What the brand limit counts by. */
  brandKey: string;
  /** Style label weights by label id. */
  styles: Record<string, number>;
}

interface Entry {
  product: RankedProduct;
  relevance: number;
  vector: Float64Array;
  similarity: number;
}

function toEntries(products: RankedProduct[], dimensions: Map<string, number>): Entry[] {
  const scores = products.map((product) => product.score);
  const low = scores.reduce((a, b) => Math.min(a, b), Number.POSITIVE_INFINITY);
  const high = scores.reduce((a, b) => Math.max(a, b), Number.NEGATIVE_INFINITY);
  return products.map((product) => {
    const vector = new Float64Array(dimensions.size);
    const length = Math.hypot(...Object.values(product.styles)) || 1;
    for (const [label, weight] of Object.entries(product.styles)) {
      vector[dimensions.get(label) as number] = weight / length;
    }
    return {
      product,
      relevance: high > low ? (product.score - low) / (high - low) : 1,
      vector,
      similarity: 0,
    };
  });
}

function dot(a: Float64Array, b: Float64Array) {
  let sum = 0;
  for (let i = 0; i < a.length; i++) sum += (a[i] as number) * (b[i] as number);
  return sum;
}

/**
 * Orders scored products into the feed (Tech Spec §6.2 step 3): by MMR over relevance and style
 * similarity, with an exploration product in every eighth position and at most 2 products of one
 * brand in any 10 cards. Fillers go in once no ranked product fits. The brand limit gives way only when every product left would break it,
 * and then the brand least present goes first.
 *
 * @param ranked - Products matched to the viewer's taste. Equal scores order by id.
 * @param fillers - Products that don't match the viewer's taste, in the order to use them.
 * @param exploration - Random products, in the order to use them.
 * @param size - Most products to return.
 * @returns The products' ids, in feed order.
 */
export function rerank(
  ranked: RankedProduct[],
  fillers: RankedProduct[],
  exploration: RankedProduct[],
  size: number,
): string[] {
  const dimensions = new Map<string, number>();
  for (const product of [...ranked, ...fillers, ...exploration]) {
    for (const label of Object.keys(product.styles)) {
      if (!dimensions.has(label)) dimensions.set(label, dimensions.size);
    }
  }
  const main = toEntries(
    [...ranked].sort((a, b) => b.score - a.score || (a.id < b.id ? -1 : 1)),
    dimensions,
  );
  const filler = toEntries(fillers, dimensions);
  const random = toEntries(exploration, dimensions);
  const picked: RankedProduct[] = [];

  const inWindow = (entry: Entry) => {
    let count = 0;
    for (const card of picked.slice(-(brandWindow - 1))) {
      if (card.brandKey === entry.product.brandKey) count++;
    }
    return count;
  };
  const mmr = (entry: Entry) => relevance * entry.relevance - (1 - relevance) * entry.similarity;
  const best = (entries: Entry[]) =>
    entries.reduce<Entry | undefined>(
      (top, entry) =>
        inWindow(entry) < brandLimit && (!top || mmr(entry) > mmr(top)) ? entry : top,
      undefined,
    );
  const first = (entries: Entry[]) => entries.find((entry) => inWindow(entry) < brandLimit);
  const leastPresent = (entries: Entry[]) =>
    entries.reduce<Entry | undefined>(
      (top, entry) => (!top || inWindow(entry) < inWindow(top) ? entry : top),
      undefined,
    );

  while (picked.length < size && main.length + filler.length + random.length > 0) {
    const explores = picked.length % explorationEvery === explorationEvery - 1;
    const next =
      (explores ? first(random) : undefined) ??
      best(main) ??
      first(filler) ??
      first(random) ??
      (leastPresent([...main, ...filler, ...random]) as Entry);
    const pool = [main, filler, random].find((entries) => entries.includes(next)) as Entry[];
    pool.splice(pool.indexOf(next), 1);
    picked.push(next.product);
    for (const entry of main) {
      entry.similarity = Math.max(entry.similarity, dot(entry.vector, next.vector));
    }
  }
  return picked.map((product) => product.id);
}
