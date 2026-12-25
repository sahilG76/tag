/** An item in a list the brand limit applies to. */
export interface BrandedItem {
  /** What the brand limit counts by. */
  brandKey: string;
  /** Whether the limit leaves the item alone. Exempt items don't count toward their brand's limit. */
  exempt?: boolean;
}

interface Queue {
  positions: number[];
  at: number;
  exempt: boolean;
  recent: number;
}

/**
 * Reorders a list so no brand has more than `limit` of any `window` items in a row, moving the
 * extra ones later and dropping none. When every item left would break the limit, the next one in
 * the given order goes first. The start of the result is the same for any `size`.
 *
 * The first `size` items only depend on the first `size` of each brand, counted apart for exempt
 * and other items.
 *
 * @param items - The items, best first.
 * @param limit - Most items of one brand in a window.
 * @param window - How many items in a row the limit covers.
 * @param size - Most items to return.
 * @returns The reordered items.
 */
export function spreadBrands<T extends BrandedItem>(
  items: readonly T[],
  { limit, window, size }: { limit: number; window: number; size: number },
): T[] {
  const byBrand = new Map<string, Queue>();
  items.forEach(({ brandKey, exempt = false }, position) => {
    const key = `${exempt} ${brandKey}`;
    const queue = byBrand.get(key);
    if (queue) queue.positions.push(position);
    else byBrand.set(key, { positions: [position], at: 0, exempt, recent: 0 });
  });
  const waiting = new Set(byBrand.values());
  const spread: T[] = [];
  const placed: Queue[] = [];
  while (spread.length < size && waiting.size > 0) {
    const leaving = placed[placed.length - window];
    if (leaving) leaving.recent--;
    let next: { queue: Queue; position: number; fits: boolean } | undefined;
    for (const queue of waiting) {
      const position = queue.positions[queue.at] as number;
      const fits = queue.exempt || queue.recent < limit;
      if (!next || (fits === next.fits ? position < next.position : fits)) {
        next = { queue, position, fits };
      }
    }
    if (!next) break;
    const { queue, position } = next;
    spread.push(items[position] as T);
    placed.push(queue);
    queue.recent++;
    queue.at++;
    if (queue.at === queue.positions.length) waiting.delete(queue);
  }
  return spread;
}
