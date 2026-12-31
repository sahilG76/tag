const DEFAULT_API_ORIGIN = "http://localhost:3000";
const MAX_BODY_BYTES = 1_000_000;
const TIMEOUT_MS = 30_000;

const REQUEST_HEADERS = [
  "accept",
  "accept-language",
  "content-type",
  "cookie",
  "origin",
  "referer",
  "sec-fetch-dest",
  "sec-fetch-mode",
  "sec-fetch-site",
  "user-agent",
];

const DROPPED_RESPONSE_HEADERS = [
  "connection",
  "content-encoding",
  "content-length",
  "keep-alive",
  "set-auth-token",
  "transfer-encoding",
];

/**
 * Passes a browser's request on to the API at `API_ORIGIN`, so the browser only talks to the web
 * app and the session cookie stays first-party. Redirects go back to the browser, nothing is
 * cached, and the session token the API also sends as a header for iOS is left out, so page scripts
 * can't read it.
 *
 * @param request - The browser's request. Its path and query are kept.
 * @returns The API's answer, `413` for a body over 1 MB, or `502` when the API can't be reached.
 */
export async function forwardToApi(request: Request): Promise<Response> {
  const body = await readBody(request);
  if (body === null) return failure(413, "body_too_large");
  try {
    const response = await fetch(apiUrl(request), {
      method: request.method,
      headers: requestHeaders(request.headers),
      redirect: "manual",
      signal: AbortSignal.any([request.signal, AbortSignal.timeout(TIMEOUT_MS)]),
      ...(body.byteLength > 0 ? { body } : {}),
    });
    return new Response(response.body, {
      status: response.status,
      headers: responseHeaders(response.headers),
    });
  } catch {
    return failure(502, "api_unavailable");
  }
}

function apiUrl(request: Request): URL {
  const { pathname, search } = new URL(request.url);
  const url = new URL(process.env.API_ORIGIN || DEFAULT_API_ORIGIN);
  url.pathname = pathname;
  url.search = search;
  return url;
}

function requestHeaders(from: Headers): Headers {
  const headers = new Headers();
  for (const name of REQUEST_HEADERS) {
    const value = from.get(name);
    if (value !== null) headers.set(name, value);
  }
  const address = from.get("x-real-ip");
  if (address !== null) headers.set("x-forwarded-for", address);
  return headers;
}

function responseHeaders(from: Headers): Headers {
  const headers = new Headers(from);
  for (const name of DROPPED_RESPONSE_HEADERS) headers.delete(name);
  headers.set("cache-control", "no-store");
  return headers;
}

async function readBody(request: Request): Promise<Uint8Array<ArrayBuffer> | null> {
  if (!request.body) return new Uint8Array();
  const chunks: Uint8Array[] = [];
  let size = 0;
  for await (const chunk of request.body) {
    size += chunk.byteLength;
    if (size > MAX_BODY_BYTES) return null;
    chunks.push(chunk);
  }
  const body = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    body.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return body;
}

function failure(status: number, error: string): Response {
  return Response.json({ error }, { status, headers: { "cache-control": "no-store" } });
}
