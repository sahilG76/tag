import { z } from "zod";
import { parseAppVersion } from "./version.js";

const envSchema = z.object({
  DATABASE_URL: z.url(),
  MIN_APP_VERSION: z.preprocess(
    (value) => (value === "" ? undefined : value),
    z
      .string()
      .refine((value) => parseAppVersion(value) !== null, "must be MAJOR.MINOR[.PATCH]")
      .default("0.0.0"),
  ),
  PORT: z.coerce.number().int().positive().default(3000),
  RAILWAY_ENVIRONMENT_ID: z.string().optional(),
  PRODUCTION_ENVIRONMENT_ID: z.string().optional(),
  DEV_ROUTES: z.string().optional(),
  DEV_ROUTES_IN_PRODUCTION: z.string().optional(),
  PIPELINE_URL: z.preprocess((value) => (value === "" ? undefined : value), z.url().optional()),
});

/** Validated process environment for the API. */
export type Env = z.infer<typeof envSchema>;

/**
 * Parses and validates the API's environment variables.
 * An empty `MIN_APP_VERSION` counts as unset.
 *
 * @param source - The raw environment, usually `process.env`.
 * @returns The validated environment with defaults applied.
 * @throws ZodError when a required variable is missing or malformed.
 */
export function loadEnv(source: NodeJS.ProcessEnv): Env {
  return envSchema.parse(source);
}

/**
 * Decides whether developer-only routes are mounted. It fails closed: on Railway they are mounted only when
 * `RAILWAY_ENVIRONMENT_ID` and `PRODUCTION_ENVIRONMENT_ID` are both set and non-empty, and either differ or
 * production opts in with an explicit `DEV_ROUTES_IN_PRODUCTION=1`. Off Railway (no `RAILWAY_ENVIRONMENT_ID`
 * at all) they are mounted only with an explicit `DEV_ROUTES=1`.
 *
 * @param env - The validated environment.
 * @returns Whether to mount developer-only routes.
 */
export function devRoutesEnabled(
  env: Pick<
    Env,
    | "RAILWAY_ENVIRONMENT_ID"
    | "PRODUCTION_ENVIRONMENT_ID"
    | "DEV_ROUTES"
    | "DEV_ROUTES_IN_PRODUCTION"
  >,
): boolean {
  const current = env.RAILWAY_ENVIRONMENT_ID;
  if (current === undefined) return env.DEV_ROUTES === "1";
  const production = env.PRODUCTION_ENVIRONMENT_ID;
  if (current === "" || !production) return false;
  return current !== production || env.DEV_ROUTES_IN_PRODUCTION === "1";
}
