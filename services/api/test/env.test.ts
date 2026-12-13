import { describe, expect, it } from "vitest";
import { devRoutesEnabled, loadEnv } from "../src/env.js";

const base = { DATABASE_URL: "postgres://localhost:5432/tag_test" };

describe("loadEnv", () => {
  it("treats an empty MIN_APP_VERSION as unset", () => {
    expect(loadEnv({ ...base, MIN_APP_VERSION: "" }).MIN_APP_VERSION).toBe("0.0.0");
  });

  it("defaults MIN_APP_VERSION when it is missing", () => {
    expect(loadEnv(base).MIN_APP_VERSION).toBe("0.0.0");
  });

  it.each(["1.2", "1.2.0"])("accepts MIN_APP_VERSION %s", (version) => {
    expect(loadEnv({ ...base, MIN_APP_VERSION: version }).MIN_APP_VERSION).toBe(version);
  });

  it.each(["latest", "42", "v1.2.0"])("rejects MIN_APP_VERSION %s", (version) => {
    expect(() => loadEnv({ ...base, MIN_APP_VERSION: version })).toThrow(/MAJOR\.MINOR/);
  });
});

describe("devRoutesEnabled", () => {
  const production = "prod-env-id";

  it("mounts dev routes outside Railway", () => {
    expect(devRoutesEnabled({})).toBe(true);
  });

  it("mounts dev routes in a Railway environment that is not production", () => {
    expect(devRoutesEnabled({ RAILWAY_ENVIRONMENT_ID: "pr-env-id", PRODUCTION_ENVIRONMENT_ID: production })).toBe(true);
  });

  it("never mounts dev routes in production", () => {
    expect(devRoutesEnabled({ RAILWAY_ENVIRONMENT_ID: production, PRODUCTION_ENVIRONMENT_ID: production })).toBe(false);
  });

  it("fails closed on Railway when PRODUCTION_ENVIRONMENT_ID is missing", () => {
    expect(devRoutesEnabled({ RAILWAY_ENVIRONMENT_ID: "some-env-id" })).toBe(false);
  });
});
