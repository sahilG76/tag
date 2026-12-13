import { describe, expect, it } from "vitest";
import { isPrEnvironment, requireDatabaseUrl } from "../seed/env.js";

describe("isPrEnvironment", () => {
  it("accepts Railway PR environment names", () => {
    expect(isPrEnvironment("tag-pr-16")).toBe(true);
  });

  it.each(["production", "staging", "tag-pr-", "pr-16-copy", undefined])("rejects %s", (name) => {
    expect(isPrEnvironment(name)).toBe(false);
  });
});

describe("requireDatabaseUrl", () => {
  it("throws when DATABASE_URL is missing", () => {
    expect(() => requireDatabaseUrl({})).toThrow("DATABASE_URL is not set");
  });
});
