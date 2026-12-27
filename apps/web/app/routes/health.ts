/**
 * Answers Railway's health check.
 *
 * @returns A plain `ok`.
 */
export function loader() {
  return new Response("ok");
}
