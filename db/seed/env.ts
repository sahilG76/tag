/**
 * Reads `DATABASE_URL`, the database the seed and type generator work on.
 *
 * @param env - The raw environment, usually `process.env`.
 * @returns The connection URL.
 * @throws Error when `DATABASE_URL` is unset or empty.
 */
export function requireDatabaseUrl(env: NodeJS.ProcessEnv): string {
  const url = env.DATABASE_URL;
  if (!url) throw new Error("DATABASE_URL is not set");
  return url;
}

/** Whether {@link deploySeedDecision} lets the seed run, and why. */
export type DeploySeedDecision = { seed: true } | { seed: false; reason: string };

/**
 * Decides whether the seed may run on a deploy. It fails closed: it seeds only inside Railway, in an
 * environment whose id differs from `PRODUCTION_ENVIRONMENT_ID`, and refuses when that variable is missing.
 * Environment ids never change, unlike names.
 *
 * @param env - The raw environment, usually `process.env`.
 * @returns `{ seed: true }`, or `{ seed: false }` with the reason it will not seed.
 */
export function deploySeedDecision(env: NodeJS.ProcessEnv): DeploySeedDecision {
  const current = env.RAILWAY_ENVIRONMENT_ID;
  const production = env.PRODUCTION_ENVIRONMENT_ID;
  if (!current)
    return {
      seed: false,
      reason: "RAILWAY_ENVIRONMENT_ID is not set, so this is not a Railway deploy",
    };
  if (!production)
    return { seed: false, reason: "refusing to seed: PRODUCTION_ENVIRONMENT_ID is not set" };
  if (current === production) return { seed: false, reason: "this is the production environment" };
  return { seed: true };
}

/** The `catalog-copy` bucket and its read-only key. */
export interface CatalogCopySettings {
  bucket: string;
  endpoint: string;
  region: string;
  accessKeyId: string;
  secretAccessKey: string;
}

/**
 * Reads the `CATALOG_COPY_READ_*` variables.
 *
 * @param env - The raw environment, usually `process.env`.
 * @returns The settings, or the names of the variables that are missing.
 */
export function catalogCopySettings(
  env: NodeJS.ProcessEnv,
): { settings: CatalogCopySettings } | { missing: string[] } {
  const missing: string[] = [];
  const read = (name: string) => {
    const value = env[`CATALOG_COPY_READ_${name}`];
    if (!value) missing.push(`CATALOG_COPY_READ_${name}`);
    return value ?? "";
  };
  const settings = {
    bucket: read("BUCKET"),
    endpoint: read("ENDPOINT"),
    region: read("REGION"),
    accessKeyId: read("ACCESS_KEY_ID"),
    secretAccessKey: read("SECRET_ACCESS_KEY"),
  };
  return missing.length > 0 ? { missing } : { settings };
}
