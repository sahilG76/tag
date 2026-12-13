import { describe, expect, it } from "vitest";
import { isSeededOnDeploy, requireDatabaseUrl } from "../seed/env.js";

describe("isSeededOnDeploy", () => {
  it.each(["tag-pr-16", "pr-b25d0a-6"])("seeds the PR environment %s", (name) => {
    expect(isSeededOnDeploy(name)).toBe(true);
  });

  it.each(["production", "", undefined])("never seeds %s", (name) => {
    expect(isSeededOnDeploy(name)).toBe(false);
  });
});

describe("requireDatabaseUrl", () => {
  it("throws when DATABASE_URL is missing", () => {
    expect(() => requireDatabaseUrl({})).toThrow("DATABASE_URL is not set");
  });
});
