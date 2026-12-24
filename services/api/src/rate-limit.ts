/** The outcome of {@link FixedWindowLimiter.take}. */
export type RateLimitResult = { ok: true } | { ok: false; retryAfterSeconds: number };

/**
 * Counts requests per key in fixed windows, in memory. Each API replica counts on its own.
 */
export class FixedWindowLimiter {
  readonly #windows = new Map<string, { startedAt: number; count: number }>();

  /**
   * @param limit - Requests allowed per key in one window.
   * @param windowMs - Window length in milliseconds.
   * @param now - The clock, replaceable in tests.
   */
  constructor(
    readonly limit: number,
    readonly windowMs: number,
    private readonly now: () => number = Date.now,
  ) {}

  /**
   * Counts one request for a key.
   *
   * @param key - Who is asking, such as a user id.
   * @returns Whether the request is allowed, and if not, when the window resets.
   */
  take(key: string): RateLimitResult {
    const now = this.now();
    this.#dropExpired(now);
    const window = this.#windows.get(key);
    if (!window) {
      this.#windows.set(key, { startedAt: now, count: 1 });
      return { ok: true };
    }
    if (window.count >= this.limit) {
      return {
        ok: false,
        retryAfterSeconds: Math.max(1, Math.ceil((window.startedAt + this.windowMs - now) / 1000)),
      };
    }
    window.count += 1;
    return { ok: true };
  }

  #dropExpired(now: number) {
    for (const [key, window] of this.#windows) {
      if (now - window.startedAt >= this.windowMs) this.#windows.delete(key);
    }
  }
}

/**
 * Remembers keys for the current UTC day, in memory, and forgets them all when the day changes.
 * Each API replica remembers on its own.
 */
export class DailyKeySet {
  #day = "";
  readonly #keys = new Set<string>();

  /**
   * @param maxKeys - Keys remembered per day; once full, no new key counts as new until tomorrow.
   * @param now - The clock, replaceable in tests.
   */
  constructor(
    readonly maxKeys: number,
    private readonly now: () => number = Date.now,
  ) {}

  /**
   * Remembers a key for today.
   *
   * @param key - Such as a user id and a query.
   * @returns True when the key is new today and there was room for it.
   */
  add(key: string): boolean {
    const day = new Date(this.now()).toISOString().slice(0, 10);
    if (day !== this.#day) {
      this.#day = day;
      this.#keys.clear();
    }
    if (this.#keys.has(key) || this.#keys.size >= this.maxKeys) return false;
    this.#keys.add(key);
    return true;
  }
}
