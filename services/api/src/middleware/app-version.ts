import type { MiddlewareHandler } from "hono";
import semver from "semver";
import { parseAppVersion } from "../version.js";

/** Request header carrying the client app's version. */
export const APP_VERSION_HEADER = "X-App-Version";

/**
 * Rejects requests from app versions below the minimum.
 * Requests without the header (web, health checks) pass through.
 *
 * @param minAppVersion - The lowest accepted version, as `MAJOR.MINOR[.PATCH]`.
 * @returns Middleware answering `426` below the minimum and `400` for a malformed header.
 * @throws Error when `minAppVersion` is not `MAJOR.MINOR[.PATCH]`.
 */
export function appVersion(minAppVersion: string): MiddlewareHandler {
  const minVersion = parseAppVersion(minAppVersion);
  if (!minVersion) {
    throw new Error(`MIN_APP_VERSION is not a version number: ${minAppVersion}`);
  }

  return async (c, next) => {
    const header = c.req.header(APP_VERSION_HEADER);
    if (header === undefined) {
      return next();
    }
    const version = parseAppVersion(header);
    if (!version) {
      return c.json({ error: "invalid_app_version" as const }, 400);
    }
    if (semver.lt(version, minVersion)) {
      return c.json({ error: "upgrade_required" as const, minVersion: minVersion.version }, 426);
    }
    return next();
  };
}
