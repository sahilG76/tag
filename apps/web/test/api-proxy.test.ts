import {
  createServer,
  type IncomingHttpHeaders,
  type RequestListener,
  type Server,
} from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, describe, expect, it, vi } from "vitest";
import { forwardToApi } from "../app/api-proxy.server";

interface Seen {
  method: string | undefined;
  url: string | undefined;
  headers: IncomingHttpHeaders;
  body: string;
}

let server: Server | undefined;

afterEach(() => {
  vi.unstubAllEnvs();
  server?.closeAllConnections();
  server?.close();
  server = undefined;
});

async function startApi(respond: RequestListener = (_, res) => res.end("{}")): Promise<Seen[]> {
  const seen: Seen[] = [];
  const api = createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    seen.push({ method: req.method, url: req.url, headers: req.headers, body });
    respond(req, res);
  });
  server = api;
  await new Promise<void>((done) => api.listen(0, "127.0.0.1", done));
  vi.stubEnv("API_ORIGIN", `http://127.0.0.1:${(api.address() as AddressInfo).port}`);
  return seen;
}

describe("forwardToApi", () => {
  it("sends the method, path, query, body and session cookie to the API", async () => {
    const seen = await startApi();

    await forwardToApi(
      new Request("https://web.test/api/auth/sign-in/social?a=1&b=%2F", {
        method: "POST",
        headers: {
          "content-type": "application/json",
          cookie: "session=abc",
          origin: "https://web.test",
        },
        body: '{"provider":"google"}',
      }),
    );

    expect(seen).toMatchObject([
      {
        method: "POST",
        url: "/api/auth/sign-in/social?a=1&b=%2F",
        body: '{"provider":"google"}',
        headers: {
          "content-type": "application/json",
          cookie: "session=abc",
          origin: "https://web.test",
        },
      },
    ]);
  });

  it("only ever calls the API's own origin", async () => {
    const seen = await startApi();

    await forwardToApi(new Request("https://web.test//evil.example/v1/me"));

    expect(seen.map(({ url }) => url)).toEqual(["//evil.example/v1/me"]);
  });

  it("tells the API the address the edge saw, not one the caller claims", async () => {
    const seen = await startApi();

    await forwardToApi(
      new Request("https://web.test/v1/me", {
        headers: {
          "x-real-ip": "203.0.113.7",
          "x-forwarded-for": "198.51.100.1",
          forwarded: "for=198.51.100.1",
        },
      }),
    );

    expect(seen[0]?.headers["x-forwarded-for"]).toBe("203.0.113.7");
    expect(seen[0]?.headers.forwarded).toBeUndefined();
  });

  it("sends no address when the edge gave none", async () => {
    const seen = await startApi();

    await forwardToApi(
      new Request("https://web.test/v1/me", { headers: { "x-forwarded-for": "198.51.100.1" } }),
    );

    expect(seen[0]?.headers["x-forwarded-for"]).toBeUndefined();
  });

  it("passes back the status, body and every cookie, and is never cached", async () => {
    await startApi((_, res) => {
      res.writeHead(401, {
        "content-type": "application/json",
        "cache-control": "public, max-age=60",
        "set-cookie": ["a=1; HttpOnly", "b=2; HttpOnly"],
      });
      res.end('{"error":"unauthorized"}');
    });

    const response = await forwardToApi(new Request("https://web.test/v1/me"));

    expect(response.status).toBe(401);
    expect(await response.json()).toEqual({ error: "unauthorized" });
    expect(response.headers.getSetCookie()).toEqual(["a=1; HttpOnly", "b=2; HttpOnly"]);
    expect(response.headers.get("cache-control")).toBe("no-store");
  });

  it("keeps the session token out of reach of page scripts", async () => {
    await startApi((_, res) => {
      res.writeHead(200, {
        "set-cookie": "better-auth.session_token=signed; HttpOnly",
        "set-auth-token": "signed",
        "access-control-expose-headers": "set-auth-token",
      });
      res.end("{}");
    });

    const response = await forwardToApi(new Request("https://web.test/api/auth/get-session"));

    expect(response.headers.getSetCookie()).toEqual(["better-auth.session_token=signed; HttpOnly"]);
    expect(response.headers.has("set-auth-token")).toBe(false);
  });

  it("leaves redirects to the browser", async () => {
    await startApi((_, res) => {
      res.writeHead(302, { location: "/sign-in?error=access_denied" });
      res.end();
    });

    const response = await forwardToApi(
      new Request("https://web.test/api/auth/callback/google?error=access_denied"),
    );

    expect(response.status).toBe(302);
    expect(response.headers.get("location")).toBe("/sign-in?error=access_denied");
  });

  it("refuses a body over 1 MB without calling the API", async () => {
    const seen = await startApi();

    const response = await forwardToApi(
      new Request("https://web.test/v1/me", { method: "PATCH", body: "x".repeat(1_000_001) }),
    );

    expect(response.status).toBe(413);
    expect(seen).toEqual([]);
  });

  it("answers 502 when the API can't be reached", async () => {
    vi.stubEnv("API_ORIGIN", "http://127.0.0.1:1");

    const response = await forwardToApi(new Request("https://web.test/v1/me"));

    expect(response.status).toBe(502);
    expect(await response.json()).toEqual({ error: "api_unavailable" });
  });
});
