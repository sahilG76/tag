import { sql } from "kysely";
import type { Db } from "./db.js";

const MIN_WORD_LENGTH = 4;
const LONG_WORD_LENGTH = 6;
const MIN_SIMILARITY = 0.3;

function edits(a: string, b: string): number {
  let beforeLast: number[] = [];
  let last = Array.from({ length: b.length + 1 }, (_, j) => j);
  for (let i = 1; i <= a.length; i++) {
    const row = [i];
    for (let j = 1; j <= b.length; j++) {
      const same = a[i - 1] === b[j - 1];
      let cost = Math.min(
        (last[j] as number) + 1,
        (row[j - 1] as number) + 1,
        (last[j - 1] as number) + (same ? 0 : 1),
      );
      if (i > 1 && j > 1 && a[i - 1] === b[j - 2] && a[i - 2] === b[j - 1]) {
        cost = Math.min(cost, (beforeLast[j - 2] as number) + 1);
      }
      row.push(cost);
    }
    beforeLast = last;
    last = row;
  }
  return last[b.length] as number;
}

function trigrams(word: string): Set<string> {
  const padded = `  ${word} `;
  return new Set(Array.from({ length: padded.length - 2 }, (_, i) => padded.slice(i, i + 3)));
}

function similarity(a: Set<string>, b: Set<string>): number {
  let shared = 0;
  for (const trigram of a) if (b.has(trigram)) shared++;
  return shared / (a.size + b.size - shared);
}

function sortedLetters(word: string): string {
  return [...word].sort().join("");
}

/** The words of the catalog, for correcting misspelled searches. */
export class WordList {
  readonly #counts: ReadonlyMap<string, number>;
  readonly #protectedWords: ReadonlySet<string>;

  /**
   * @param counts - How many products have each lowercase word.
   * @param protectedWords - Lowercase words that are never corrected, such as brand names.
   */
  constructor(counts: ReadonlyMap<string, number>, protectedWords: ReadonlySet<string>) {
    this.#counts = counts;
    this.#protectedWords = protectedWords;
  }

  /**
   * Finds the catalog word a misspelled one most likely meant: at most 1 edit away for 4 or 5
   * letters and 2 for longer, where swapping two neighboring letters is 1 edit. Fewest edits wins,
   * then trigram similarity, then the word more products have.
   *
   * @param word - A lowercase word.
   * @returns The catalog word, or null when the word is known, too short or not close to any.
   */
  closest(word: string): string | null {
    if (word.length < MIN_WORD_LENGTH) return null;
    if (this.#counts.has(word) || this.#protectedWords.has(word)) return null;
    const most = word.length < LONG_WORD_LENGTH ? 1 : 2;
    const wordTrigrams = trigrams(word);
    const letters = sortedLetters(word);
    let best: { word: string; distance: number; similarity: number; count: number } | null = null;
    for (const [candidate, count] of this.#counts) {
      if (candidate.length < MIN_WORD_LENGTH) continue;
      if (Math.abs(candidate.length - word.length) > most) continue;
      const distance = edits(word, candidate);
      if (distance > most) continue;
      const alike = similarity(wordTrigrams, trigrams(candidate));
      if (alike < MIN_SIMILARITY && sortedLetters(candidate) !== letters) continue;
      const closer = best
        ? best.distance - distance ||
          alike - best.similarity ||
          count - best.count ||
          (candidate < best.word ? 1 : -1)
        : 1;
      if (closer > 0) best = { word: candidate, distance, similarity: alike, count };
    }
    return best?.word ?? null;
  }
}

/**
 * Reads the words of listed products' titles, brands, stores, product types and label names, and
 * protects the brand and store names of every product, listed or not.
 *
 * @param db - The database.
 * @returns The word list.
 */
export async function loadWordList(db: Db): Promise<WordList> {
  const { rows } = await sql<{ word: string; count: number }>`
    select word, count(*)::integer as count
    from products, regexp_split_to_table(lower(products.search_text), '[^[:alpha:]]+') as word
    where products.listed and length(word) >= ${sql.lit(MIN_WORD_LENGTH)}
    group by word
  `.execute(db);
  const names = await sql<{ word: string }>`
    select distinct word
    from (select distinct brand, store_name from products) as names,
      regexp_split_to_table(lower(concat_ws(' ', names.brand, names.store_name)), '[^[:alpha:]]+') as word
  `.execute(db);
  return new WordList(
    new Map(rows.map((row) => [row.word, row.count])),
    new Set(names.rows.map((row) => row.word)),
  );
}

/** Keeps a {@link WordList} in memory and reloads it in the background once it is old. */
export class CatalogWords {
  readonly #load: () => Promise<WordList>;
  readonly #lifetimeMs: number;
  #current: { list: WordList; loadedAt: number } | null = null;
  #loading: Promise<WordList> | null = null;

  /**
   * @param load - Loads the list.
   * @param lifetimeMs - How long a list is used before it is loaded again.
   */
  constructor(load: () => Promise<WordList>, lifetimeMs: number) {
    this.#load = load;
    this.#lifetimeMs = lifetimeMs;
  }

  /**
   * Gives the list, waiting only for the first load. An old list is returned while the next loads,
   * and kept if that load fails.
   *
   * @returns The word list.
   */
  async get(): Promise<WordList> {
    if (!this.#current) return this.#refresh();
    if (Date.now() - this.#current.loadedAt >= this.#lifetimeMs) {
      this.#refresh().catch((error: unknown) => {
        console.error("word list refresh failed", error instanceof Error ? error.name : "unknown");
      });
    }
    return this.#current.list;
  }

  #refresh(): Promise<WordList> {
    this.#loading ??= this.#load()
      .then((list) => {
        this.#current = { list, loadedAt: Date.now() };
        return list;
      })
      .finally(() => {
        this.#loading = null;
      });
    return this.#loading;
  }
}
