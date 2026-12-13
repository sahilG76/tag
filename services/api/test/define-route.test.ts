import { z } from "@hono/zod-openapi";
import { describe, expect, it } from "vitest";
import { createRouter, defineRoute } from "../src/routes/define-route.js";

const ok = { 200: { description: "ok" } };

describe("defineRoute", () => {
  it.each([400, 426])("rejects a route that redefines %i", (status) => {
    expect(() =>
      defineRoute({
        method: "get",
        path: "/thing",
        responses: { ...ok, [status]: { description: "mine" } },
      }),
    ).toThrow(`GET /thing redefines shared response ${status}`);
  });

  it("adds the shared 400 and 426 responses", () => {
    const route = defineRoute({ method: "get", path: "/thing", responses: ok });

    expect(Object.keys(route.responses).sort()).toEqual(["200", "400", "426"]);
  });
});

describe("createRouter", () => {
  const route = defineRoute({
    method: "get",
    path: "/items",
    request: { query: z.object({ limit: z.coerce.number().int().positive() }) },
    responses: ok,
  });
  const app = createRouter().openapi(route, (c) => c.body(null, 200));

  it("answers a request that fails validation with the InvalidRequest body", async () => {
    const res = await app.request("/items?limit=-1");

    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({
      error: "invalid_request",
      issues: [{ path: "limit", message: expect.any(String) }],
    });
  });

  it("passes a valid request to the handler", async () => {
    expect((await app.request("/items?limit=5")).status).toBe(200);
  });
});
