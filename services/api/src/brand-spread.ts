/** An item in a list the brand limit applies to. */
export interface BrandedItem {
  /** What the brand limit counts by. */
  brandKey: string;
}

/**
 * Reorders a list so no brand has more than `limit` of any `window` items in a row, moving the
 * extra ones later and dropping none. When every item left would break the limit, the next one in
 * the given order goes first. The start of the result is the same for any `size`.
 *
 * The first `size` items only depend on the first `size` of the list and of each brand in it.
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
  const queues = new Map<string, { at: number; positions: number[] }>();
  items.forEach((item, position) => {
    const queue = queues.get(item.brandKey);
    if (queue) queue.positions.push(position);
    else queues.set(item.brandKey, { at: 0, positions: [position] });
  });
  const spread: T[] = [];
  const recent = (brandKey: string) =>
    spread.slice(-(window - 1)).filter((item) => item.brandKey === brandKey).length;
  while (spread.length < size) {
    let next: { brandKey: string; position: number; fits: boolean } | undefined;
    for (const [brandKey, queue] of queues) {
      const position = queue.positions[queue.at];
      if (position === undefined) continue;
      const fits = recent(brandKey) < limit;
      if (!next || (fits === next.fits ? position < next.position : fits)) {
        next = { brandKey, position, fits };
      }
    }
    if (!next) break;
    spread.push(items[next.position] as T);
    (queues.get(next.brandKey) as { at: number }).at++;
  }
  return spread;
}
