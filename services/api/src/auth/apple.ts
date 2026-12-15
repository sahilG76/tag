import { importPKCS8, SignJWT } from "jose";

/** Apple's token endpoint, used to exchange an authorization code for a refresh token. */
export const APPLE_TOKEN_URL = "https://appleid.apple.com/auth/token";

const clientSecretLifetimeSeconds = 180 * 24 * 60 * 60;

/** The Sign in with Apple key from the Apple Developer account. */
export interface AppleSigningKey {
  teamId: string;
  keyId: string;
  /** The `.p8` key's PEM text. */
  privateKey: string;
}

/**
 * Signs the client secret Apple requires on its token endpoint: an ES256 JWT issued by the team,
 * for one client id, valid for 180 days (Apple's maximum is six months).
 *
 * @param key - The Sign in with Apple key.
 * @param clientId - The app's bundle id (native sign-in) or the Services ID (web sign-in).
 * @param now - The issue time, in seconds since the epoch.
 * @returns The signed client secret.
 */
export async function appleClientSecret(
  key: AppleSigningKey,
  clientId: string,
  now = Math.floor(Date.now() / 1000),
): Promise<string> {
  const privateKey = await importPKCS8(key.privateKey, "ES256");
  return new SignJWT({})
    .setProtectedHeader({ alg: "ES256", kid: key.keyId })
    .setIssuer(key.teamId)
    .setSubject(clientId)
    .setAudience("https://appleid.apple.com")
    .setIssuedAt(now)
    .setExpirationTime(now + clientSecretLifetimeSeconds)
    .sign(privateKey);
}

/** Why Apple refused an authorization code exchange. */
export class AppleTokenError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
  ) {
    super(`Apple token endpoint answered ${status}: ${code}`);
    this.name = "AppleTokenError";
  }
}

/**
 * Exchanges a native Sign in with Apple authorization code for Apple's refresh token, which is
 * needed later to revoke the user's tokens when they delete their account.
 *
 * @param key - The Sign in with Apple key.
 * @param bundleId - The app's bundle id, the client id the code was issued to.
 * @param authorizationCode - The code from `ASAuthorizationAppleIDCredential.authorizationCode`.
 * @returns The refresh token.
 * @throws AppleTokenError when Apple refuses the code or answers without a refresh token.
 */
export async function exchangeAppleAuthorizationCode(
  key: AppleSigningKey,
  bundleId: string,
  authorizationCode: string,
): Promise<string> {
  const response = await fetch(APPLE_TOKEN_URL, {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      client_id: bundleId,
      client_secret: await appleClientSecret(key, bundleId),
      code: authorizationCode,
      grant_type: "authorization_code",
    }),
    redirect: "error",
  });
  const body = (await response.json().catch(() => ({}))) as {
    refresh_token?: unknown;
    error?: unknown;
  };
  if (!response.ok) {
    throw new AppleTokenError(
      response.status,
      typeof body.error === "string" ? body.error : "unknown",
    );
  }
  if (typeof body.refresh_token !== "string" || body.refresh_token === "") {
    throw new AppleTokenError(response.status, "missing_refresh_token");
  }
  return body.refresh_token;
}
