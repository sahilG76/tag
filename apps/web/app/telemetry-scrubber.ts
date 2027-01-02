import type { Breadcrumb, ErrorEvent } from "@sentry/react-router";

const REMOVED_KEYS = new Set([
  "http.query",
  "http.fragment",
  "url.query",
  "url.fragment",
  "query_string",
  "fragment",
  "cookies",
]);

const RULES: [RegExp, string][] = [
  [/(\/v\d+\/usernames\/).+?(?=\/available)/g, "$1{username}"],
  [/(\/v\d+\/usernames\/)(?!\{username\})[^/?#\s]+/g, "$1{username}"],
  [/(\/v\d+\/users\/)(?!search(?:[/?#\s]|$))[^/?#\s]+/g, "$1{username}"],
  [/(\/v\d+\/invites\/)[^/?#\s]+/g, "$1{code}"],
  [/((?:^|[^\w/.-]|:\/\/[^/?#\s]+)\/u\/)[^/?#\s]+/g, "$1{username}"],
  [/((?:^|[^\w/.-]|:\/\/[^/?#\s]+)\/i\/)[^/?#\s]+/g, "$1{code}"],
  [/((?:[A-Za-z][A-Za-z0-9+.-]*:\/\/|(?:^|[^\w/.-])\/)[^?#\s]*)[?#]\S*/g, "$1"],
];

/**
 * Scrubs every URL and path in a text.
 *
 * @param text - A URL or path, or text that may hold some.
 * @returns The text without query strings and fragments, and with placeholders for usernames and invite codes.
 */
export function scrubText(text: string): string {
  return RULES.reduce(
    (result, [pattern, replacement]) => result.replace(pattern, replacement),
    text,
  );
}

/**
 * Scrubs a breadcrumb about to be recorded.
 *
 * @param breadcrumb - The breadcrumb.
 * @returns A scrubbed copy.
 */
export function scrubBreadcrumb(breadcrumb: Breadcrumb): Breadcrumb {
  return scrubValue(breadcrumb);
}

/**
 * Scrubs an error about to be sent: every text in it, wherever it sits. The user is cut down to their id.
 *
 * @param event - The error event.
 * @returns A scrubbed copy.
 */
export function scrubEvent(event: ErrorEvent): ErrorEvent {
  const { sdkProcessingMetadata, user, ...details } = event;
  return {
    ...scrubValue(details),
    ...(sdkProcessingMetadata ? { sdkProcessingMetadata } : {}),
    ...(user?.id === undefined ? {} : { user: { id: user.id } }),
  };
}

function scrubValue<Value>(value: Value): Value;
function scrubValue(value: unknown): unknown {
  if (typeof value === "string") return scrubText(value);
  if (value instanceof URL) return scrubText(value.href);
  if (Array.isArray(value)) return value.map((item) => scrubValue(item));
  if (!isPlainObject(value)) return value;
  return Object.fromEntries(
    Object.entries(value)
      .filter(([key]) => !REMOVED_KEYS.has(key))
      .map(([key, item]) => [key, scrubValue(item)]),
  );
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  if (typeof value !== "object" || value === null) return false;
  const prototype = Object.getPrototypeOf(value);
  return prototype === Object.prototype || prototype === null;
}
