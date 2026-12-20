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
