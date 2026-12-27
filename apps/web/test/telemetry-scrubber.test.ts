import type { ErrorEvent } from "@sentry/react-router";
import { describe, expect, it } from "vitest";
import { scrubBreadcrumb, scrubEvent, scrubText } from "../app/telemetry-scrubber";

describe("scrubText", () => {
  it.each([
    ["https://api.tag.example/v1/me/search?q=red%20dress", "https://api.tag.example/v1/me/search"],
    ["GET /v1/search?q=linen&sort=newest failed", "GET /v1/search failed"],
    ["https://api.tag.example/v1/users/search?q=ava", "https://api.tag.example/v1/users/search"],
    ["/v1/users/ava/boards?x=1", "/v1/users/{username}/boards"],
    ["/v1/users/search.party", "/v1/users/{username}"],
    ["/v1/usernames/ben.k/available", "/v1/usernames/{username}/available"],
    ["/v1/usernames/a b?c/available", "/v1/usernames/{username}/available"],
    ["/v1/invites/Xy12", "/v1/invites/{code}"],
    ["https://tag.example/i/Xy12?ref=sms", "https://tag.example/i/{code}"],
    ["/i/Xy12", "/i/{code}"],
    ["https://tag.example/u/ava#boards", "https://tag.example/u/{username}"],
    ["/u/ava", "/u/{username}"],
    ["Failed to load '/u/ava'", "Failed to load '/u/{username}"],
    ["/u/ava.data?_routes=root", "/u/{username}"],
    ["/api/auth/callback/google?code=secret&state=1", "/api/auth/callback/google"],
    ["/sign-in?error=access_denied", "/sign-in"],
    ["/b/1#part", "/b/1"],
    ["https://tag.example/assets/u/entry.js", "https://tag.example/assets/u/entry.js"],
    ["Is it linen? Yes", "Is it linen? Yes"],
  ])("%s", (text, scrubbed) => {
    expect(scrubText(text)).toBe(scrubbed);
  });
});

describe("scrubBreadcrumb", () => {
  it("scrubs navigations and requests", () => {
    expect(
      scrubBreadcrumb({
        category: "navigation",
        data: { from: "/u/ava?x=1", to: "/i/Xy12", "http.query": "q=linen", status_code: 200 },
      }),
    ).toEqual({
      category: "navigation",
      data: { from: "/u/{username}", to: "/i/{code}", status_code: 200 },
    });
  });
});

describe("scrubEvent", () => {
  it("scrubs every part and keeps only the user's id", () => {
    const event: ErrorEvent = {
      type: undefined,
      transaction: "/u/ava",
      message: "Failed /v1/search?q=linen",
      user: { id: "user-1", email: "ava@example.com", username: "ava", name: "Ava" },
      request: {
        url: "https://tag.example/i/Xy12?ref=sms",
        query_string: "ref=sms",
        cookies: { session: "secret" },
        headers: { Referer: "https://tag.example/u/ava" },
      },
      exception: {
        values: [
          {
            type: "Error",
            value: "https://tag.example/v1/users/ava failed",
            stacktrace: { frames: [{ filename: "https://tag.example/u/ava?x=1", lineno: 3 }] },
          },
        ],
      },
      breadcrumbs: [{ message: "GET /v1/users/ava" }],
      extra: { link: new URL("https://tag.example/i/Xy12") },
      contexts: { page: { urls: ["https://tag.example/u/ava"], "url.query": "x=1" } },
    };

    expect(scrubEvent(event)).toEqual({
      type: undefined,
      transaction: "/u/{username}",
      message: "Failed /v1/search",
      user: { id: "user-1" },
      request: {
        url: "https://tag.example/i/{code}",
        headers: { Referer: "https://tag.example/u/{username}" },
      },
      exception: {
        values: [
          {
            type: "Error",
            value: "https://tag.example/v1/users/{username} failed",
            stacktrace: { frames: [{ filename: "https://tag.example/u/{username}", lineno: 3 }] },
          },
        ],
      },
      breadcrumbs: [{ message: "GET /v1/users/{username}" }],
      extra: { link: "https://tag.example/i/{code}" },
      contexts: { page: { urls: ["https://tag.example/u/{username}"] } },
    });
  });

  it("drops a user without an id", () => {
    expect(scrubEvent({ type: undefined, user: { email: "ava@example.com" } })).toEqual({
      type: undefined,
    });
  });
});
