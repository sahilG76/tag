import { createPrivateKey, sign } from "node:crypto";
import { getApplePublicKey } from "better-auth/social-providers";
import { jwtVerify } from "jose";

/** Apple's token endpoint, used to exchange an authorization code for a refresh token. */
export const APPLE_TOKEN_URL = "https://appleid.apple.com/auth/token";

/** Apple's revoke endpoint, used to revoke a refresh token when an account is deleted. */
export const APPLE_REVOKE_URL = "https://appleid.apple.com/auth/revoke";

/** How long a client secret is valid. Each one is signed when a request needs it. */
export const APPLE_CLIENT_SECRET_LIFETIME_SECONDS = 5 * 60;

/** How long to wait for Apple's token endpoint before giving up. */
export const APPLE_TOKEN_TIMEOUT_MS = 5000;

/** The Sign in with Apple key from the Apple Developer account. */
export interface AppleSigningKey {
  teamId: string;
  keyId: string;
  /** The `.p8` key's PEM text. */
  privateKey: string;
}

function base64url(value: string | Buffer): string {
  return Buffer.from(value).toString("base64url");
}

/**
 * Signs the client secret Apple requires on its token endpoint: an ES256 JWT issued by the team
 * for one client id, valid for {@link APPLE_CLIENT_SECRET_LIFETIME_SECONDS}. Synchronous, so it
 * can be signed on demand wherever a secret is read.
 *
 * @param key - The Sign in with Apple key.
 * @param clientId - The app's bundle id (native sign-in) or the Services ID (web sign-in).
 * @param now - The issue time, in seconds since the epoch.
 * @returns The signed client secret.
 */
export function appleClientSecret(
  key: AppleSigningKey,
  clientId: string,
  now = Math.floor(Date.now() / 1000),
): string {
  const header = base64url(JSON.stringify({ alg: "ES256", kid: key.keyId }));
  const payload = base64url(
    JSON.stringify({
      iss: key.teamId,
      sub: clientId,
      aud: "https://appleid.apple.com",
      iat: now,
      exp: now + APPLE_CLIENT_SECRET_LIFETIME_SECONDS,
    }),
  );
  const signature = sign("sha256", Buffer.from(`${header}.${payload}`), {
    key: createPrivateKey(key.privateKey),
    dsaEncoding: "ieee-p1363",
  });
  return `${header}.${payload}.${base64url(signature)}`;
}

/**
 * Why an authorization code exchange failed. Carries only the HTTP status and Apple's error code,
 * never the code or tokens, so it is safe to log.
 */
export class AppleTokenError extends Error {
  constructor(
    /** Apple's HTTP status, or `0` when Apple didn't answer. */
    readonly status: number,
    /** Apple's `error` field, or `timeout`, `network`, `missing_refresh_token` or `invalid_id_token`. */
    readonly code: string,
  ) {
    super(`Apple token endpoint: ${status} ${code}`);
    this.name = "AppleTokenError";
  }
}

/** What an authorization code exchange returns. */
export interface AppleTokens {
  refreshToken: string;
  /** The `sub` of Apple's verified ID token: the Apple account the code belongs to. */
  subject: string;
}

async function verifiedSubject(idToken: unknown, bundleId: string): Promise<string> {
  if (typeof idToken !== "string") throw new AppleTokenError(200, "invalid_id_token");
  try {
    const { payload } = await jwtVerify(idToken, (header) => getApplePublicKey(header.kid ?? ""), {
      issuer: "https://appleid.apple.com",
      audience: bundleId,
      algorithms: ["RS256"],
    });
    if (!payload.sub) throw new Error("no subject");
    return payload.sub;
  } catch {
    throw new AppleTokenError(200, "invalid_id_token");
  }
}

/**
 * Exchanges a native Sign in with Apple authorization code for Apple's refresh token, which is
 * needed later to revoke the user's tokens when they delete their account. Apple's ID token in
 * the same answer is verified against Apple's keys, to tell which Apple account the code is for.
 *
 * @param key - The Sign in with Apple key.
 * @param bundleId - The app's bundle id, the client id the code was issued to.
 * @param authorizationCode - The code from `ASAuthorizationAppleIDCredential.authorizationCode`.
 * @param timeoutMs - How long to wait for Apple.
 * @returns The refresh token and the Apple account it belongs to.
 * @throws AppleTokenError when Apple refuses the code, answers without a refresh token or a valid ID token, or doesn't answer in time.
 */
export async function exchangeAppleAuthorizationCode(
  key: AppleSigningKey,
  bundleId: string,
  authorizationCode: string,
  timeoutMs = APPLE_TOKEN_TIMEOUT_MS,
): Promise<AppleTokens> {
  let response: Response;
  let body: { refresh_token?: unknown; id_token?: unknown; error?: unknown };
  try {
    response = await fetch(APPLE_TOKEN_URL, {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        client_id: bundleId,
        client_secret: appleClientSecret(key, bundleId),
        code: authorizationCode,
        grant_type: "authorization_code",
      }),
      redirect: "error",
      signal: AbortSignal.timeout(timeoutMs),
    });
    body = (await response.json().catch(() => ({}))) as typeof body;
  } catch (error) {
    const timedOut = error instanceof DOMException && error.name === "TimeoutError";
    throw new AppleTokenError(0, timedOut ? "timeout" : "network");
  }
  if (!response.ok) {
    throw new AppleTokenError(
      response.status,
      typeof body.error === "string" ? body.error : "unknown",
    );
  }
  if (typeof body.refresh_token !== "string" || body.refresh_token === "") {
    throw new AppleTokenError(response.status, "missing_refresh_token");
  }
  return {
    refreshToken: body.refresh_token,
    subject: await verifiedSubject(body.id_token, bundleId),
  };
}

/** What Apple said to one revoke request. */
export type AppleRevokeOutcome =
  /** Apple revoked the token. */
  | "revoked"
  /** Apple answered `invalid_grant`: the token was already revoked or has expired. */
  | "invalid_grant"
  /** Apple refused our request with any other `4xx`, such as `invalid_client`: our credentials are wrong. */
  | "misconfigured"
  /** Apple failed or didn't answer in time; trying again later may work. */
  | "unavailable";

/**
 * Revokes a Sign in with Apple refresh token for one client id, so the app no longer appears under
 * the user's Apple ID. Never throws, and never logs the token or the client secret.
 *
 * @param key - The Sign in with Apple key.
 * @param clientId - The client id the token may have been issued to: the bundle id or the Services ID.
 * @param refreshToken - Apple's refresh token, decrypted.
 * @param timeoutMs - How long to wait for Apple.
 * @returns How Apple answered.
 */
export async function revokeAppleRefreshToken(
  key: AppleSigningKey,
  clientId: string,
  refreshToken: string,
  timeoutMs = APPLE_TOKEN_TIMEOUT_MS,
): Promise<AppleRevokeOutcome> {
  let response: Response;
  try {
    response = await fetch(APPLE_REVOKE_URL, {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        client_id: clientId,
        client_secret: appleClientSecret(key, clientId),
        token: refreshToken,
        token_type_hint: "refresh_token",
      }),
      redirect: "error",
      signal: AbortSignal.timeout(timeoutMs),
    });
  } catch {
    return "unavailable";
  }
  if (response.ok) return "revoked";
  const body = (await response.json().catch(() => ({}))) as { error?: unknown };
  if (response.status >= 500 || response.status === 429) {
    console.error("apple token revoke failed", { status: response.status });
    return "unavailable";
  }
  if (body.error === "invalid_grant") return "invalid_grant";
  console.error("apple token revoke refused", {
    status: response.status,
    code: typeof body.error === "string" ? body.error : "unknown",
  });
  return "misconfigured";
}
