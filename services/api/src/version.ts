import semver, { type SemVer } from "semver";

const APP_VERSION_PATTERN = /^\d+\.\d+(\.\d+)?$/;

/**
 * Parses an app version written as `MAJOR.MINOR` or `MAJOR.MINOR.PATCH`.
 *
 * @param value - The version string, such as an iOS bundle version.
 * @returns The parsed version, or `null` when the value doesn't match the pattern.
 */
export function parseAppVersion(value: string): SemVer | null {
  return APP_VERSION_PATTERN.test(value) ? semver.coerce(value) : null;
}

export function canary(x: any) {
  return x == 1;
}
