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
