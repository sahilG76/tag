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

  it("mounts dev routes in a Railway PR environment", () => {
    expect(
      devRoutesEnabled({
        RAILWAY_ENVIRONMENT_ID: "pr-env-id",
        PRODUCTION_ENVIRONMENT_ID: production,
      }),
    ).toBe(true);
  });

  it("does not mount dev routes in production without DEV_ROUTES_IN_PRODUCTION", () => {
    expect(
      devRoutesEnabled({
        RAILWAY_ENVIRONMENT_ID: production,
        PRODUCTION_ENVIRONMENT_ID: production,
        DEV_ROUTES: "1",
      }),
    ).toBe(false);
  });

  it.each(["0", "", "true", "yes"])(
    "does not mount dev routes in production when DEV_ROUTES_IN_PRODUCTION is %j",
    (value) => {
      expect(
        devRoutesEnabled({
          RAILWAY_ENVIRONMENT_ID: production,
          PRODUCTION_ENVIRONMENT_ID: production,
          DEV_ROUTES_IN_PRODUCTION: value,
        }),
      ).toBe(false);
    },
  );

  it("mounts dev routes in production with DEV_ROUTES_IN_PRODUCTION=1", () => {
    expect(
      devRoutesEnabled({
        RAILWAY_ENVIRONMENT_ID: production,
        PRODUCTION_ENVIRONMENT_ID: production,
        DEV_ROUTES_IN_PRODUCTION: "1",
      }),
    ).toBe(true);
  });

  it("keeps PR environments mounted regardless of DEV_ROUTES_IN_PRODUCTION", () => {
    expect(
      devRoutesEnabled({
        RAILWAY_ENVIRONMENT_ID: "pr-env-id",
        PRODUCTION_ENVIRONMENT_ID: production,
        DEV_ROUTES_IN_PRODUCTION: "0",
      }),
    ).toBe(true);
  });

  it("fails closed when DEV_ROUTES_IN_PRODUCTION is set but PRODUCTION_ENVIRONMENT_ID is missing", () => {
    expect(
      devRoutesEnabled({ RAILWAY_ENVIRONMENT_ID: production, DEV_ROUTES_IN_PRODUCTION: "1" }),
    ).toBe(false);
  });

  it("ignores DEV_ROUTES_IN_PRODUCTION locally", () => {
    expect(devRoutesEnabled({ DEV_ROUTES_IN_PRODUCTION: "1" })).toBe(false);
  });

  it("fails closed on Railway when PRODUCTION_ENVIRONMENT_ID is missing", () => {
    expect(devRoutesEnabled({ RAILWAY_ENVIRONMENT_ID: "pr-env-id" })).toBe(false);
  });

  it("fails closed on Railway when PRODUCTION_ENVIRONMENT_ID is empty", () => {
    expect(
      devRoutesEnabled({ RAILWAY_ENVIRONMENT_ID: "pr-env-id", PRODUCTION_ENVIRONMENT_ID: "" }),
    ).toBe(false);
  });

  it("fails closed when RAILWAY_ENVIRONMENT_ID is empty", () => {
    expect(
      devRoutesEnabled({
        RAILWAY_ENVIRONMENT_ID: "",
        PRODUCTION_ENVIRONMENT_ID: production,
        DEV_ROUTES: "1",
      }),
    ).toBe(false);
  });

  it("fails closed when RAILWAY_ENVIRONMENT_ID is missing and DEV_ROUTES is not set", () => {
    expect(devRoutesEnabled({ PRODUCTION_ENVIRONMENT_ID: production })).toBe(false);
  });

  it.each(["0", "", "true", "yes"])("fails closed locally when DEV_ROUTES is %j", (value) => {
    expect(devRoutesEnabled({ DEV_ROUTES: value })).toBe(false);
  });

  it("mounts dev routes locally with DEV_ROUTES=1", () => {
    expect(devRoutesEnabled({ DEV_ROUTES: "1" })).toBe(true);
  });
});
