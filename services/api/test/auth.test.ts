import { createHash, randomUUID } from "node:crypto";
import { symmetricDecrypt } from "better-auth/crypto";
import { decodeJwt, decodeProtectedHeader, importSPKI, jwtVerify } from "jose";
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { createApp } from "../src/app.js";
import { AppleTokenError, exchangeAppleAuthorizationCode } from "../src/auth/apple.js";
import { createAuth, loadAuthConfig } from "../src/auth/auth.js";
import { loadAuthEnv } from "../src/auth/env.js";
import {
  appleBundleId,
  appleServiceId,
  googleWebClientId,
  mockProviders,
  type ProviderMock,
  testApp,
  testSecret,
  webOrigin,
} from "./auth.js";
import { testDb } from "./db.js";

const uuidV7 = /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;

const db = testDb();
let mock: ProviderMock;
const emails: string[] = [];

function uniqueEmail(provider: string): string {
  const email = `${provider}.${randomUUID()}@auth-test.invalid`;
  emails.push(email);
  return email;
}

beforeEach(async () => {
  mock = await mockProviders();
});

afterEach(() => {
  mock.restore();
});

afterAll(async () => {
  if (emails.length > 0) await db.deleteFrom("user").where("email", "in", emails).execute();
  await db.destroy();
});

type App = ReturnType<typeof testApp>["app"];

async function signInWithIdToken(
  app: App,
  provider: "apple" | "google",
  token: string,
  extra: Record<string, unknown> = {},
) {
  return app.request("/api/auth/sign-in/social", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ provider, idToken: { token, ...extra } }),
  });
}

function getMe(app: App, headers: Record<string, string> = {}) {
  return app.request("/v1/me", { headers });
}

function sessionCookie(response: Response): string {
  return response.headers
    .getSetCookie()
    .map((cookie) => cookie.split(";")[0])
    .join("; ");
}

describe("sign-in with an ID token (iOS)", () => {
  it("signs in with Apple and calls an authed endpoint with the bearer token", async () => {
    const { app } = testApp(db, mock);
    const email = uniqueEmail("apple");
    const sub = `apple-${randomUUID()}`;

    const res = await signInWithIdToken(app, "apple", await mock.appleIdToken({ sub, email }));

    expect(res.status).toBe(200);
    const bearer = res.headers.get("set-auth-token");
    expect(bearer).toBeTruthy();
    const me = await getMe(app, { authorization: `Bearer ${bearer}` });
    expect(me.status).toBe(200);
    const { id } = (await me.json()) as { id: string };
    expect(id).toMatch(uuidV7);
    const account = await db
      .selectFrom("account")
      .select(["providerId", "accountId"])
      .where("userId", "=", id)
      .executeTakeFirstOrThrow();
    expect(account).toEqual({ providerId: "apple", accountId: sub });
  });

  it("signs in with Google and calls an authed endpoint with the bearer token", async () => {
    const { app } = testApp(db, mock);
    const email = uniqueEmail("google");

    const res = await signInWithIdToken(app, "google", await mock.googleIdToken({ email }));

    expect(res.status).toBe(200);
    const me = await getMe(app, { authorization: `Bearer ${res.headers.get("set-auth-token")}` });
    expect(me.status).toBe(200);
    const { id } = (await me.json()) as { id: string };
    expect(id).toMatch(uuidV7);
    const user = await db
      .selectFrom("user")
      .select(["email", "name"])
      .where("id", "=", id)
      .executeTakeFirstOrThrow();
    expect(user).toEqual({ email, name: "Google User" });
  });

  it("accepts Apple's hashed nonce when the app sends the raw one", async () => {
    const { app } = testApp(db, mock);
    const nonce = randomUUID();
    const token = await mock.appleIdToken({
      email: uniqueEmail("apple"),
      nonce: createHash("sha256").update(nonce).digest("hex"),
    });

    expect((await signInWithIdToken(app, "apple", token, { nonce })).status).toBe(200);
    expect((await signInWithIdToken(app, "apple", token, { nonce: "other" })).status).toBe(401);
  });

  it("finds the same user on the next sign-in", async () => {
    const { app } = testApp(db, mock);
    const claims = { sub: `apple-${randomUUID()}`, email: uniqueEmail("apple") };
    const ids: string[] = [];

    for (let attempt = 0; attempt < 2; attempt++) {
      const res = await signInWithIdToken(app, "apple", await mock.appleIdToken(claims));
      const me = await getMe(app, { authorization: `Bearer ${res.headers.get("set-auth-token")}` });
      ids.push(((await me.json()) as { id: string }).id);
    }

    expect(ids[0]).toBe(ids[1]);
  });

  it("rejects a token signed by a key the provider never published", async () => {
    const { app } = testApp(db, mock);

    const res = await signInWithIdToken(
      app,
      "apple",
      await mock.forgedIdToken("https://appleid.apple.com", appleBundleId),
    );

    expect(res.status).toBe(401);
  });

  it.each([
    ["another app's audience", { aud: "com.someone.else" }],
    ["another issuer", { iss: "https://evil.example" }],
    ["an expired token", { exp: Math.floor(Date.now() / 1000) - 60 }],
  ])("rejects %s", async (_, claims) => {
    const { app } = testApp(db, mock);

    const res = await signInWithIdToken(
      app,
      "apple",
      await mock.appleIdToken({ email: uniqueEmail("apple"), ...claims }),
    );

    expect(res.status).toBe(401);
  });

  it("answers 404 for a provider that isn't configured", async () => {
    const { app } = testApp(db, mock, { apple: {} });

    const res = await signInWithIdToken(app, "apple", await mock.appleIdToken());

    expect(res.status).toBe(404);
  });
});

describe("session middleware", () => {
  it("answers 401 without a session", async () => {
    const { app } = testApp(db, mock);

    const res = await getMe(app);

    expect(res.status).toBe(401);
    expect(await res.json()).toEqual({ error: "unauthorized" });
  });

  it.each(["Bearer not-a-token", "Bearer a.b", "Basic dXNlcjpwYXNz"])(
    "answers 401 to %s",
    async (authorization) => {
      const { app } = testApp(db, mock);

      expect((await getMe(app, { authorization })).status).toBe(401);
    },
  );

  it("refuses the unsigned session token as a bearer token", async () => {
    const { app } = testApp(db, mock);
    const res = await signInWithIdToken(
      app,
      "google",
      await mock.googleIdToken({ email: uniqueEmail("google") }),
    );
    const { token } = (await res.json()) as { token: string };

    expect((await getMe(app, { authorization: `Bearer ${token}` })).status).toBe(401);
  });

  it("refuses a token signed with another secret", async () => {
    const { app } = testApp(db, mock);
    const { app: otherApp } = testApp(db, mock, { secret: `${testSecret}-other` });
    const res = await signInWithIdToken(
      otherApp,
      "google",
      await mock.googleIdToken({ email: uniqueEmail("google") }),
    );

    const me = await getMe(app, { authorization: `Bearer ${res.headers.get("set-auth-token")}` });

    expect(me.status).toBe(401);
  });

  it("answers 401 after sign-out", async () => {
    const { app } = testApp(db, mock);
    const res = await signInWithIdToken(
      app,
      "google",
      await mock.googleIdToken({ email: uniqueEmail("google") }),
    );
    const authorization = `Bearer ${res.headers.get("set-auth-token")}`;

    const signOut = await app.request("/api/auth/sign-out", {
      method: "POST",
      headers: { authorization, origin: webOrigin },
    });

    expect(signOut.status).toBe(200);
    expect((await getMe(app, { authorization })).status).toBe(401);
  });

  it("signs out an iOS bearer session that sends no Origin", async () => {
    const { app } = testApp(db, mock);
    const res = await signInWithIdToken(
      app,
      "apple",
      await mock.appleIdToken({ email: uniqueEmail("apple") }),
    );
    const authorization = `Bearer ${res.headers.get("set-auth-token")}`;

    const signOut = await app.request("/api/auth/sign-out", {
      method: "POST",
      headers: { authorization },
    });

    expect(signOut.status).toBe(200);
    expect((await getMe(app, { authorization })).status).toBe(401);
  });

  it("renews the session cookie when it refreshes the session", async () => {
    const { app } = testApp(db, mock);
    const res = await signInWithIdToken(
      app,
      "google",
      await mock.googleIdToken({ email: uniqueEmail("google") }),
    );
    const cookie = sessionCookie(res);
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(Date.now() + 2 * 24 * 60 * 60 * 1000);
    try {
      const me = await getMe(app, { cookie });

      expect(me.status).toBe(200);
      const renewed = me.headers.getSetCookie().find((c) => c.includes("session_token="));
      expect(renewed).toBeDefined();
      const maxAge = Number(/Max-Age=(\d+)/i.exec(renewed ?? "")?.[1]);
      expect(maxAge).toBeGreaterThan(6 * 24 * 60 * 60);
    } finally {
      vi.useRealTimers();
    }
  });

  it("still refuses a cookie sign-out from an untrusted origin", async () => {
    const { app } = testApp(db, mock);
    const res = await signInWithIdToken(
      app,
      "google",
      await mock.googleIdToken({ email: uniqueEmail("google") }),
    );
    const cookie = sessionCookie(res);

    const signOut = await app.request("/api/auth/sign-out", {
      method: "POST",
      headers: { cookie, origin: "https://evil.example" },
    });

    expect(signOut.status).toBe(403);
    expect((await getMe(app, { cookie })).status).toBe(200);
  });
});

describe("sign-in with a redirect (web)", () => {
  it("signs in with Google through the callback and gets a cookie session", async () => {
    const { app } = testApp(db, mock);
    const email = uniqueEmail("google");

    const start = await app.request("/api/auth/sign-in/social", {
      method: "POST",
      headers: { "content-type": "application/json", origin: webOrigin },
      body: JSON.stringify({ provider: "google", callbackURL: `${webOrigin}/welcome` }),
    });
    expect(start.status).toBe(200);
    const authorizeUrl = new URL(((await start.json()) as { url: string }).url);
    expect(authorizeUrl.origin + authorizeUrl.pathname).toBe(
      "https://accounts.google.com/o/oauth2/v2/auth",
    );
    expect(authorizeUrl.searchParams.get("client_id")).toBe(googleWebClientId);
    expect(authorizeUrl.searchParams.get("redirect_uri")).toBe(
      `${webOrigin}/api/auth/callback/google`,
    );

    mock.googleTokenIdToken = await mock.googleIdToken({ email, aud: googleWebClientId });
    const state = authorizeUrl.searchParams.get("state") ?? "";
    const callback = await app.request(
      `/api/auth/callback/google?code=web-code&state=${encodeURIComponent(state)}`,
      { headers: { cookie: sessionCookie(start) } },
    );

    expect(callback.status).toBe(302);
    expect(callback.headers.get("location")).toBe(`${webOrigin}/welcome`);
    expect(mock.tokenRequests.at(-1)?.body.get("code")).toBe("web-code");
    expect(mock.tokenRequests.at(-1)?.body.get("redirect_uri")).toBe(
      `${webOrigin}/api/auth/callback/google`,
    );
    const me = await getMe(app, { cookie: sessionCookie(callback) });
    expect(me.status).toBe(200);
  });

  it("returns a sign-in that can't be matched to its start to the web app's Sign in page", async () => {
    const { app } = testApp(db, mock);

    const callback = await app.request("/api/auth/callback/google?code=web-code&state=unknown");

    expect(callback.status).toBe(302);
    expect(callback.headers.get("location")).toMatch(new RegExp(`^${webOrigin}/sign-in\\?error=`));
  });

  it("refuses a callback URL outside the trusted web origins", async () => {
    const { app } = testApp(db, mock);

    const res = await app.request("/api/auth/sign-in/social", {
      method: "POST",
      headers: { "content-type": "application/json", origin: webOrigin },
      body: JSON.stringify({ provider: "google", callbackURL: "https://evil.example/steal" }),
    });

    expect(res.status).toBe(403);
  });

  it("starts Apple web sign-in with the Services ID and a form post", async () => {
    const { app } = testApp(db, mock);

    const res = await app.request("/api/auth/sign-in/social", {
      method: "POST",
      headers: { "content-type": "application/json", origin: webOrigin },
      body: JSON.stringify({ provider: "apple", callbackURL: `${webOrigin}/welcome` }),
    });

    expect(res.status).toBe(200);
    const url = new URL(((await res.json()) as { url: string }).url);
    expect(url.origin).toBe("https://appleid.apple.com");
    expect(url.searchParams.get("client_id")).toBe(appleServiceId);
    expect(url.searchParams.get("response_mode")).toBe("form_post");
  });

  function appleWebApp() {
    const config = loadAuthConfig(
      loadAuthEnv({
        BETTER_AUTH_SECRET: testSecret,
        BETTER_AUTH_URL: "http://localhost:3000",
        WEB_ORIGINS: webOrigin,
        APPLE_SERVICE_ID: appleServiceId,
        APPLE_TEAM_ID: "TEAMID0001",
        APPLE_KEY_ID: mock.appleKeyId,
        APPLE_PRIVATE_KEY: mock.applePrivateKey,
      }),
    );
    return createApp({
      db,
      auth: createAuth(db, config),
      apple: config.apple,
      webOrigins: config.trustedOrigins,
      minAppVersion: "0.0.0",
      devRoutes: false,
    });
  }

  async function appleWebSignIn(app: App) {
    const start = await app.request("/api/auth/sign-in/social", {
      method: "POST",
      headers: { "content-type": "application/json", origin: webOrigin },
      body: JSON.stringify({ provider: "apple", callbackURL: `${webOrigin}/welcome` }),
    });
    const authorizeUrl = new URL(((await start.json()) as { url: string }).url);
    mock.appleTokenResponse = {
      status: 200,
      body: {
        access_token: "apple-access-token",
        token_type: "Bearer",
        expires_in: 3600,
        refresh_token: "apple-web-refresh-token",
        id_token: await mock.appleIdToken({
          aud: appleServiceId,
          email: uniqueEmail("apple"),
          nonce: authorizeUrl.searchParams.get("nonce") ?? undefined,
        }),
      },
    };
    const state = authorizeUrl.searchParams.get("state") ?? "";
    const callback = await app.request(
      `/api/auth/callback/apple?code=web-code&state=${encodeURIComponent(state)}`,
      { headers: { cookie: sessionCookie(start) } },
    );
    expect(callback.status).toBe(302);
    expect(callback.headers.get("location")).toBe(`${webOrigin}/welcome`);
    const clientSecret = mock.tokenRequests.at(-1)?.body.get("client_secret") ?? "";
    const { payload } = await jwtVerify(
      clientSecret,
      await importSPKI(mock.applePublicKey, "ES256"),
      { issuer: "TEAMID0001", subject: appleServiceId, audience: "https://appleid.apple.com" },
    );
    return { clientSecret, iat: payload.iat ?? 0, exp: payload.exp ?? 0 };
  }

  it("signs a fresh Apple client secret for a web sign-in long after startup", async () => {
    const app = appleWebApp();
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(Date.now() + 200 * 24 * 60 * 60 * 1000);
    try {
      const { iat } = await appleWebSignIn(app);

      expect(Math.abs(iat - Math.floor(Date.now() / 1000))).toBeLessThan(60);
    } finally {
      vi.useRealTimers();
    }
  });

  it("signs a new Apple client secret on each callback, after the first has expired", async () => {
    const app = appleWebApp();
    vi.useFakeTimers({ toFake: ["Date"] });
    try {
      const first = await appleWebSignIn(app);
      vi.setSystemTime(Date.now() + 10 * 60 * 1000);
      const now = Math.floor(Date.now() / 1000);
      expect(first.exp).toBeLessThan(now);

      const second = await appleWebSignIn(app);

      expect(second.clientSecret).not.toBe(first.clientSecret);
      expect(Math.abs(second.iat - now)).toBeLessThan(60);
      expect(second.exp).toBeGreaterThan(now);
    } finally {
      vi.useRealTimers();
    }
  });

  it("answers CORS preflights from the web app with credentials", async () => {
    const { app } = testApp(db, mock);

    const res = await app.request("/v1/me", {
      method: "OPTIONS",
      headers: { origin: webOrigin, "access-control-request-method": "GET" },
    });

    expect(res.headers.get("access-control-allow-origin")).toBe(webOrigin);
    expect(res.headers.get("access-control-allow-credentials")).toBe("true");
  });

  it("gives a session cookie to an ID-token sign-in too", async () => {
    const { app } = testApp(db, mock);
    const res = await signInWithIdToken(
      app,
      "apple",
      await mock.appleIdToken({ email: uniqueEmail("apple") }),
    );

    expect((await getMe(app, { cookie: sessionCookie(res) })).status).toBe(200);
  });
});

describe("POST /v1/me/apple-authorization", () => {
  async function signedInWithApple(app: App) {
    const sub = `apple-${randomUUID()}`;
    const res = await signInWithIdToken(
      app,
      "apple",
      await mock.appleIdToken({ sub, email: uniqueEmail("apple") }),
    );
    const authorization = `Bearer ${res.headers.get("set-auth-token")}`;
    const me = await getMe(app, { authorization });
    return { authorization, sub, userId: ((await me.json()) as { id: string }).id };
  }

  async function appleTokens(sub: string, claims: Record<string, unknown> = {}) {
    return {
      status: 200,
      body: {
        access_token: "apple-access-token",
        refresh_token: "apple-refresh-token",
        id_token: await mock.appleIdToken({ sub, ...claims }),
      },
    };
  }

  async function storedRefreshToken(userId: string) {
    const { refreshToken } = await db
      .selectFrom("account")
      .select("refreshToken")
      .where("userId", "=", userId)
      .where("providerId", "=", "apple")
      .executeTakeFirstOrThrow();
    return refreshToken;
  }

  function postCode(app: App, authorization: string | undefined, authorizationCode = "apple-code") {
    return app.request("/v1/me/apple-authorization", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        ...(authorization ? { authorization } : {}),
      },
      body: JSON.stringify({ authorizationCode }),
    });
  }

  it("stores Apple's refresh token, encrypted", async () => {
    const { app, auth } = testApp(db, mock);
    const { authorization, sub, userId } = await signedInWithApple(app);
    mock.appleTokenResponse = await appleTokens(sub);

    const res = await postCode(app, authorization);

    expect(res.status).toBe(204);
    const request = mock.tokenRequests.at(-1);
    expect(request?.body.get("client_id")).toBe(appleBundleId);
    expect(request?.body.get("code")).toBe("apple-code");
    expect(request?.body.get("grant_type")).toBe("authorization_code");
    const clientSecret = request?.body.get("client_secret") ?? "";
    expect(decodeProtectedHeader(clientSecret)).toMatchObject({
      alg: "ES256",
      kid: mock.appleKeyId,
    });
    expect(decodeJwt(clientSecret)).toMatchObject({
      iss: "TEAMID0001",
      sub: appleBundleId,
      aud: "https://appleid.apple.com",
    });
    const { refreshToken } = await db
      .selectFrom("account")
      .select("refreshToken")
      .where("userId", "=", userId)
      .where("providerId", "=", "apple")
      .executeTakeFirstOrThrow();
    expect(refreshToken).not.toContain("apple-refresh-token");
    expect(
      await symmetricDecrypt({ key: (await auth.$context).secretConfig, data: refreshToken ?? "" }),
    ).toBe("apple-refresh-token");
  });

  it("answers 422 when the code belongs to another Apple account", async () => {
    const { app } = testApp(db, mock);
    const { authorization, userId } = await signedInWithApple(app);
    mock.appleTokenResponse = await appleTokens(`apple-${randomUUID()}`);

    const res = await postCode(app, authorization);

    expect(res.status).toBe(422);
    expect(await res.json()).toEqual({ error: "apple_account_mismatch" });
    expect(await storedRefreshToken(userId)).toBeNull();
  });

  it.each([
    ["no ID token", async () => ({ status: 200, body: { refresh_token: "apple-refresh-token" } })],
    [
      "an ID token signed by an unpublished key",
      async () => ({
        status: 200,
        body: {
          refresh_token: "apple-refresh-token",
          id_token: await mock.forgedIdToken("https://appleid.apple.com", appleBundleId),
        },
      }),
    ],
  ])("refuses Apple's answer with %s", async (_, response) => {
    const { app } = testApp(db, mock);
    const { authorization, userId } = await signedInWithApple(app);
    mock.appleTokenResponse = await response();
    const log = vi.spyOn(console, "error").mockImplementation(() => {});

    const res = await postCode(app, authorization);

    expect(res.status).toBe(503);
    expect(await storedRefreshToken(userId)).toBeNull();
    log.mockRestore();
  });

  it("refuses an ID token issued to another app", async () => {
    const { app } = testApp(db, mock);
    const { authorization, sub, userId } = await signedInWithApple(app);
    mock.appleTokenResponse = await appleTokens(sub, { aud: "com.someone.else" });
    const log = vi.spyOn(console, "error").mockImplementation(() => {});

    const res = await postCode(app, authorization);

    expect(res.status).toBe(503);
    expect(await storedRefreshToken(userId)).toBeNull();
    log.mockRestore();
  });

  it("answers 422 when Apple refuses the code", async () => {
    const { app } = testApp(db, mock);
    const { authorization } = await signedInWithApple(app);
    mock.appleTokenResponse = { status: 400, body: { error: "invalid_grant" } };

    const res = await postCode(app, authorization);

    expect(res.status).toBe(422);
    expect(await res.json()).toEqual({ error: "invalid_authorization_code" });
  });

  it("answers 503 and logs no secrets when Apple refuses our credentials", async () => {
    const { app } = testApp(db, mock);
    const { authorization } = await signedInWithApple(app);
    mock.appleTokenResponse = { status: 400, body: { error: "invalid_client" } };
    const log = vi.spyOn(console, "error").mockImplementation(() => {});

    const res = await postCode(app, authorization, "secret-apple-code");

    expect(res.status).toBe(503);
    expect(await res.json()).toEqual({ error: "apple_unavailable" });
    expect(log).toHaveBeenCalledWith("apple authorization code exchange failed", {
      status: 400,
      code: "invalid_client",
    });
    const logged = JSON.stringify(log.mock.calls);
    expect(logged).not.toContain("secret-apple-code");
    expect(logged).not.toContain(mock.tokenRequests.at(-1)?.body.get("client_secret"));
    expect(logged).not.toMatch(/@/);
    log.mockRestore();
  });

  it("gives up on Apple after the timeout", async () => {
    mock.appleTokenHangs = true;
    const key = { teamId: "TEAMID0001", keyId: mock.appleKeyId, privateKey: mock.applePrivateKey };

    const exchange = exchangeAppleAuthorizationCode(key, appleBundleId, "apple-code", 50);

    await expect(exchange).rejects.toEqual(new AppleTokenError(0, "timeout"));
  });

  it("answers 409 for a user who signed in with Google", async () => {
    const { app } = testApp(db, mock);
    const res = await signInWithIdToken(
      app,
      "google",
      await mock.googleIdToken({ email: uniqueEmail("google") }),
    );

    const post = await postCode(app, `Bearer ${res.headers.get("set-auth-token")}`);

    expect(post.status).toBe(409);
    expect(mock.tokenRequests).toHaveLength(0);
  });

  it("answers 503 without the Apple key", async () => {
    const { app } = testApp(db);
    const { authorization } = await signedInWithApple(app);

    const res = await postCode(app, authorization);

    expect(res.status).toBe(503);
    expect(await res.json()).toEqual({ error: "apple_unavailable" });
  });

  it("answers 401 without a session", async () => {
    const { app } = testApp(db, mock);

    expect((await postCode(app, undefined)).status).toBe(401);
  });

  it("answers 400 to an empty code", async () => {
    const { app } = testApp(db, mock);
    const { authorization } = await signedInWithApple(app);

    expect((await postCode(app, authorization, "")).status).toBe(400);
  });
});

describe("user table", () => {
  it("deletes sessions and accounts with the user", async () => {
    const { app } = testApp(db, mock);
    const res = await signInWithIdToken(
      app,
      "apple",
      await mock.appleIdToken({ email: uniqueEmail("apple") }),
    );
    const me = await getMe(app, { authorization: `Bearer ${res.headers.get("set-auth-token")}` });
    const { id } = (await me.json()) as { id: string };

    await db.deleteFrom("user").where("id", "=", id).execute();

    const sessions = await db.selectFrom("session").where("userId", "=", id).selectAll().execute();
    const accounts = await db.selectFrom("account").where("userId", "=", id).selectAll().execute();
    expect([...sessions, ...accounts]).toEqual([]);
  });

  it("refuses a profile for a user that doesn't exist", async () => {
    await expect(
      db
        .insertInto("profiles")
        .values({ user_id: randomUUID(), username: "nobody.here", name: "Nobody" })
        .execute(),
    ).rejects.toThrow(/foreign key/);
  });
});

describe("sign-in environment", () => {
  const base = { BETTER_AUTH_SECRET: testSecret, BETTER_AUTH_URL: "https://api.tag.test" };

  it("requires BETTER_AUTH_SECRET", () => {
    expect(() => loadAuthEnv({})).toThrow(/BETTER_AUTH_SECRET/);
  });

  it("refuses a short secret", () => {
    expect(() => loadAuthEnv({ BETTER_AUTH_SECRET: "short" })).toThrow(/32 characters/);
  });

  it("falls back to the Railway public domain", () => {
    const config = loadAuthConfig(
      loadAuthEnv({
        BETTER_AUTH_SECRET: testSecret,
        RAILWAY_PUBLIC_DOMAIN: "api-pr-1.up.railway.app",
      }),
    );

    expect(config.baseURL).toBe("https://api-pr-1.up.railway.app");
  });

  it("refuses to start without a public origin", () => {
    expect(() => loadAuthConfig(loadAuthEnv({ BETTER_AUTH_SECRET: testSecret }))).toThrow(
      /BETTER_AUTH_URL/,
    );
  });

  it("turns a provider on only when its variables are set", () => {
    const config = loadAuthConfig(
      loadAuthEnv({ ...base, APPLE_BUNDLE_ID: "", WEB_ORIGINS: "https://a.test, https://b.test" }),
    );

    expect(config.apple).toEqual({});
    expect(config.google).toEqual({});
    expect(config.trustedOrigins).toEqual(["https://a.test", "https://b.test"]);
  });
});
