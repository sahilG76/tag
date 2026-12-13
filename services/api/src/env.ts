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
 * Decides whether developer-only routes are mounted. It fails closed like the deploy seed: they run
 * locally (outside Railway) or in a Railway environment whose id differs from `PRODUCTION_ENVIRONMENT_ID`,
 * and never on Railway when that variable is missing.
 *
 * @param env - The validated environment.
 * @returns Whether to mount developer-only routes.
 */
export function devRoutesEnabled(env: Pick<Env, "RAILWAY_ENVIRONMENT_ID" | "PRODUCTION_ENVIRONMENT_ID">): boolean {
  const current = env.RAILWAY_ENVIRONMENT_ID;
  if (!current) return true;
  const production = env.PRODUCTION_ENVIRONMENT_ID;
  return Boolean(production) && current !== production;
}
