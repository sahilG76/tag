import { QueryClient } from "@tanstack/react-query";
import { describe, expect, it } from "vitest";
import { createApiClient, createApiHooks, type Schema } from "../src/index.js";

const baseUrl = process.env.API_URL ?? "http://localhost:3000";

describe("generated client against a running API", () => {
  it("calls GET /v1/health", async () => {
    const api = createApiClient({ baseUrl });

    const { data, error, response } = await api.GET("/v1/health");

    expect(error).toBeUndefined();
    expect(response.status).toBe(200);
    const health: Schema<"Health"> | undefined = data;
    expect(health).toEqual({ status: "ok", db: "ok" });
  });

  it("returns the typed 400 body for a malformed X-App-Version", async () => {
    const api = createApiClient({ baseUrl, headers: { "X-App-Version": "not-a-version" } });

    const { data, error, response } = await api.GET("/v1/health");

    expect(data).toBeUndefined();
    expect(response.status).toBe(400);
    expect(error).toEqual({ error: "invalid_app_version" });
  });

  it("fetches through the TanStack Query hooks' query options", async () => {
    const hooks = createApiHooks(createApiClient({ baseUrl }));
    const queryClient = new QueryClient();

    const health = await queryClient.fetchQuery(hooks.queryOptions("get", "/v1/health"));

    expect(health).toEqual({ status: "ok", db: "ok" });
  });
});
