import { z } from "zod";

const envSchema = z.object({
  DATABASE_URL: z.url(),
  MIN_APP_VERSION: z.string().default("0.0.0"),
  PORT: z.coerce.number().int().positive().default(3000),
});

/** Validated process environment for the API. */
export type Env = z.infer<typeof envSchema>;

/**
 * Parses and validates the API's environment variables.
 *
 * @param source - The raw environment, usually `process.env`.
 * @returns The validated environment with defaults applied.
 * @throws ZodError when a required variable is missing or malformed.
 */
export function loadEnv(source: NodeJS.ProcessEnv): Env {
  return envSchema.parse(source);
}
