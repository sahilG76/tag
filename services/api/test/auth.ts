import { randomUUID } from "node:crypto";
import { exportJWK, exportPKCS8, exportSPKI, generateKeyPair, type JWK, SignJWT } from "jose";
import { vi } from "vitest";
import { type AppDeps, createApp } from "../src/app.js";
import { type AuthConfig, createAuth } from "../src/auth/auth.js";
import type { Db } from "../src/db.js";

export const appleBundleId = "app.tag.test";
export const appleServiceId = "app.tag.test.web";
export const googleIosClientId = "ios-client.apps.googleusercontent.com";
export const googleWebClientId = "web-client.apps.googleusercontent.com";

const APPLE_KEYS_URL = "https://appleid.apple.com/auth/keys";
const APPLE_TOKEN_URL = "https://appleid.apple.com/auth/token";
const APPLE_REVOKE_URL = "https://appleid.apple.com/auth/revoke";
const GOOGLE_CERTS_URL = "https://www.googleapis.com/oauth2/v3/certs";
const GOOGLE_TOKEN_URL = "https://oauth2.googleapis.com/token";

interface SigningKey {
  privateKey: Awaited<ReturnType<typeof generateKeyPair>>["privateKey"];
  jwk: JWK;
}

async function rsaKey(kid: string): Promise<SigningKey> {
  const { privateKey, publicKey } = await generateKeyPair("RS256", { extractable: true });
  return { privateKey, jwk: { ...(await exportJWK(publicKey)), kid, alg: "RS256", use: "sig" } };
}

export interface ProviderMock {
  /** Signs an ID token as Apple would. */
  appleIdToken: (claims?: Record<string, unknown>) => Promise<string>;
  /** Signs an ID token as Google would. */
  googleIdToken: (claims?: Record<string, unknown>) => Promise<string>;
  /** Signs a token with a key the providers never published. */
  forgedIdToken: (issuer: string, audience: string) => Promise<string>;
  /** Requests the API made to the providers' token endpoints. */
  tokenRequests: { url: string; body: URLSearchParams }[];
  /** What Apple's token endpoint answers next. */
  appleTokenResponse: { status: number; body: Record<string, unknown> };
  /** Whether Apple's token endpoint never answers (until the request is aborted). */
  appleTokenHangs: boolean;
  /** Requests the API made to Apple's revoke endpoint. */
  revokeRequests: URLSearchParams[];
  /** What Apple's revoke endpoint answers next. */
  appleRevokeResponse: { status: number; body: Record<string, unknown> };
  /** What Apple's revoke endpoint answers next for one client id, over `appleRevokeResponse`. */
  appleRevokeResponseFor: Record<string, { status: number; body: Record<string, unknown> }>;
  /** Whether Apple's revoke endpoint never answers (until the request is aborted). */
  appleRevokeHangs: boolean;
  /** The ID token Google's token endpoint returns for a redirect sign-in. */
  googleTokenIdToken: string | undefined;
  /** The Apple `.p8` key, as PEM. */
  applePrivateKey: string;
  /** The `.p8` key's public half, as PEM, to verify client secrets. */
  applePublicKey: string;
  appleKeyId: string;
  restore: () => void;
}

async function sign(
  key: SigningKey,
  issuer: string,
  audience: string,
  claims: Record<string, unknown>,
): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  return new SignJWT({
    iss: issuer,
    aud: audience,
    sub: randomUUID(),
    iat: now,
    exp: now + 600,
    email_verified: true,
    ...claims,
  })
    .setProtectedHeader({ alg: "RS256", kid: key.jwk.kid ?? "" })
    .sign(key.privateKey);
}

/**
 * Replaces `fetch` with Apple's and Google's public keys and token endpoints, backed by keys made
 * for the test, so ID tokens are verified for real against a mocked JWKS.
 */
export async function mockProviders(): Promise<ProviderMock> {
  const [apple, google, forged] = await Promise.all([
    rsaKey("apple-test-key"),
    rsaKey("google-test-key"),
    rsaKey("apple-test-key"),
  ]);
  const p8 = await generateKeyPair("ES256", { extractable: true });

  const mock: ProviderMock = {
    appleIdToken: (claims = {}) =>
      sign(apple, "https://appleid.apple.com", appleBundleId, {
        email: "apple.user@privaterelay.appleid.com",
        ...claims,
      }),
    googleIdToken: (claims = {}) =>
      sign(google, "https://accounts.google.com", googleIosClientId, {
        email: "google.user@gmail.com",
        name: "Google User",
        ...claims,
      }),
    forgedIdToken: (issuer, audience) => sign(forged, issuer, audience, {}),
    tokenRequests: [],
    appleTokenResponse: { status: 200, body: {} },
    appleTokenHangs: false,
    revokeRequests: [],
    appleRevokeResponse: { status: 200, body: {} },
    appleRevokeResponseFor: {},
    appleRevokeHangs: false,
    googleTokenIdToken: undefined,
    applePrivateKey: await exportPKCS8(p8.privateKey),
    applePublicKey: await exportSPKI(p8.publicKey),
    appleKeyId: "APPLEKEY01",
    restore: () => vi.unstubAllGlobals(),
  };

  const json = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body), {
      status,
      headers: { "content-type": "application/json" },
    });

  const untilAborted = (signal: AbortSignal) =>
    new Promise<Response>((_, reject) => {
      if (signal.aborted) reject(signal.reason);
      signal.addEventListener("abort", () => reject(signal.reason));
    });

  vi.stubGlobal("fetch", async (input: string | URL | Request, init?: RequestInit) => {
    const request = new Request(input, init);
    const signal = init?.signal ?? request.signal;
    const url = request.url.split("?")[0];
    if (url === APPLE_KEYS_URL) return json({ keys: [apple.jwk] });
    if (url === GOOGLE_CERTS_URL) return json({ keys: [google.jwk] });
    if (url === APPLE_REVOKE_URL) {
      const body = new URLSearchParams(await request.text());
      mock.revokeRequests.push(body);
      if (mock.appleRevokeHangs) {
        return untilAborted(signal);
      }
      const response =
        mock.appleRevokeResponseFor[body.get("client_id") ?? ""] ?? mock.appleRevokeResponse;
      return json(response.body, response.status);
    }
    if (url === APPLE_TOKEN_URL || url === GOOGLE_TOKEN_URL) {
      mock.tokenRequests.push({ url, body: new URLSearchParams(await request.text()) });
      if (url === APPLE_TOKEN_URL) {
        if (mock.appleTokenHangs) {
          return untilAborted(signal);
        }
        return json(mock.appleTokenResponse.body, mock.appleTokenResponse.status);
      }
      return json({
        access_token: "google-access-token",
        token_type: "Bearer",
        expires_in: 3600,
        id_token: mock.googleTokenIdToken,
      });
    }
    throw new Error(`unexpected fetch in test: ${request.method} ${request.url}`);
  });

  return mock;
}

export const testSecret = "test-only-not-a-real-secret-000000000000";
export const webOrigin = "https://web.tag.test";

/**
 * Builds the API with sign-in configured for the test providers.
 *
 * @param db - The test database.
 * @param mock - The provider mock whose Apple key signs client secrets.
 * @param overrides - Sign-in settings to replace.
 * @param deps - The photo store, the rate limiters and whether to mount developer-only routes.
 */
export function testApp(
  db: Db,
  mock?: ProviderMock,
  overrides: Partial<AuthConfig> = {},
  deps: Partial<
    Pick<
      AppDeps,
      | "photos"
      | "usernameLimiter"
      | "searchLimiter"
      | "suggestionsLimiter"
      | "profileSearchLimiter"
      | "userSearchLimiter"
      | "userProfileLimiter"
      | "friendRequestLimiter"
      | "inviteLimiter"
      | "inviteLookupLimiter"
      | "exploreLimiter"
      | "impressionsLimiter"
      | "devRoutes"
      | "refreshProduct"
    >
  > = {},
) {
  const config: AuthConfig = {
    secret: testSecret,
    baseURL: "http://localhost:3000",
    trustedOrigins: [webOrigin],
    apple: {
      bundleId: appleBundleId,
      serviceId: appleServiceId,
      ...(mock
        ? {
            signingKey: {
              teamId: "TEAMID0001",
              keyId: mock.appleKeyId,
              privateKey: mock.applePrivateKey,
            },
          }
        : {}),
    },
    google: {
      iosClientId: googleIosClientId,
      webClientId: googleWebClientId,
      webClientSecret: "google-web-client-secret",
    },
    ...overrides,
  };
  const auth = createAuth(db, config);
  const app = createApp({
    db,
    auth,
    apple: config.apple,
    webOrigins: config.trustedOrigins,
    minAppVersion: "0.0.0",
    devRoutes: false,
    ...deps,
  });
  return { app, auth, config };
}

/**
 * Builds the API for tests that don't sign in.
 *
 * @param db - The test database.
 * @param options - The minimum app version and whether to mount developer-only routes.
 */
export function plainApp(
  db: Db,
  {
    minAppVersion = "0.0.0",
    devRoutes = false,
    refreshProduct = null,
  }: Pick<Partial<AppDeps>, "minAppVersion" | "devRoutes" | "refreshProduct"> = {},
) {
  const auth = createAuth(db, {
    secret: testSecret,
    baseURL: "http://localhost:3000",
    trustedOrigins: [],
    apple: {},
    google: {},
  });
  return createApp({
    db,
    auth,
    apple: {},
    webOrigins: [],
    minAppVersion,
    devRoutes,
    refreshProduct,
  });
}
