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
 * Tells whether the seed may run on deploy: in any Railway environment except `production`.
 * Railway exposes no PR flag at runtime and its PR environment names vary (`tag-pr-6`, `pr-b25d0a-6`),
 * so the rule excludes production rather than matching PR names.
 *
 * @param name - `RAILWAY_ENVIRONMENT_NAME`, if set.
 * @returns `false` for `production` and for an unset or empty name (outside Railway), otherwise `true`.
 */
export function isSeededOnDeploy(name: string | undefined): boolean {
  return name !== undefined && name !== "" && name !== "production";
}
