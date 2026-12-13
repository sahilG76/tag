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

/**
 * Tells whether a Railway environment is a PR environment, which Railway names `<project>-pr-<number>`.
 *
 * @param name - `RAILWAY_ENVIRONMENT_NAME`, if set.
 * @returns `true` only for PR environments; `production` and unset names are `false`.
 */
export function isPrEnvironment(name: string | undefined): boolean {
  return name !== undefined && /-pr-\d+$/.test(name);
}
