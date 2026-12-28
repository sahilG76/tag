import { describe, expect, it } from "vitest";
import { catalogCopySettings, deploySeedDecision, requireDatabaseUrl } from "../seed/env.js";

const production = "dfbdede9-683c-4a14-841c-b9f69ce80bf6";
const preview = "ba8e5f05-2add-46a7-beb3-31a73b9d6976";

describe("deploySeedDecision", () => {
  it("seeds an environment whose id differs from production's", () => {
    expect(
      deploySeedDecision({
        RAILWAY_ENVIRONMENT_ID: preview,
        PRODUCTION_ENVIRONMENT_ID: production,
      }),
    ).toEqual({ seed: true });
  });

  it("never seeds production, whatever it is named", () => {
    const decision = deploySeedDecision({
      RAILWAY_ENVIRONMENT_ID: production,
      RAILWAY_ENVIRONMENT_NAME: "renamed",
      PRODUCTION_ENVIRONMENT_ID: production,
    });
    expect(decision).toEqual({ seed: false, reason: "this is the production environment" });
  });

  it.each([undefined, ""])("refuses when PRODUCTION_ENVIRONMENT_ID is %j", (value) => {
    const decision = deploySeedDecision({
      RAILWAY_ENVIRONMENT_ID: preview,
      PRODUCTION_ENVIRONMENT_ID: value,
    });
    expect(decision).toEqual({
      seed: false,
      reason: "refusing to seed: PRODUCTION_ENVIRONMENT_ID is not set",
    });
  });

  it("does not seed outside Railway", () => {
    expect(deploySeedDecision({ PRODUCTION_ENVIRONMENT_ID: production }).seed).toBe(false);
  });
});

describe("requireDatabaseUrl", () => {
  it("throws when DATABASE_URL is missing", () => {
    expect(() => requireDatabaseUrl({})).toThrow("DATABASE_URL is not set");
  });
});

describe("catalogCopySettings", () => {
  const env = {
    CATALOG_COPY_READ_BUCKET: "catalog-copy-abc123",
    CATALOG_COPY_READ_ENDPOINT: "https://storage.example.com",
    CATALOG_COPY_READ_REGION: "auto",
    CATALOG_COPY_READ_ACCESS_KEY_ID: "id",
    CATALOG_COPY_READ_SECRET_ACCESS_KEY: "secret",
  };

  it("reads the read-only key", () => {
    expect(catalogCopySettings(env)).toEqual({
      settings: {
        bucket: "catalog-copy-abc123",
        endpoint: "https://storage.example.com",
        region: "auto",
        accessKeyId: "id",
        secretAccessKey: "secret",
      },
    });
  });

  it("names every variable that is missing", () => {
    expect(
      catalogCopySettings({
        ...env,
        CATALOG_COPY_READ_REGION: "",
        CATALOG_COPY_READ_BUCKET: undefined,
      }),
    ).toEqual({ missing: ["CATALOG_COPY_READ_BUCKET", "CATALOG_COPY_READ_REGION"] });
  });
});
