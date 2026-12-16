import { z } from "zod";

const optional = z.preprocess((value) => (value === "" ? undefined : value), z.string().optional());

const optionalList = z.preprocess(
  (value) => (value === "" ? undefined : value),
  z
    .string()
    .optional()
    .transform((value) =>
      value === undefined
        ? []
        : value
            .split(",")
            .map((item) => item.trim())
            .filter(Boolean),
    ),
);

const authEnvSchema = z.object({
  BETTER_AUTH_SECRET: z.string().min(32, "must be at least 32 characters"),
  BETTER_AUTH_URL: z.preprocess((value) => (value === "" ? undefined : value), z.url().optional()),
  RAILWAY_PUBLIC_DOMAIN: optional,
  WEB_ORIGINS: optionalList,
  APPLE_BUNDLE_ID: optional,
  APPLE_SERVICE_ID: optional,
  APPLE_TEAM_ID: optional,
  APPLE_KEY_ID: optional,
  APPLE_PRIVATE_KEY: optional,
  GOOGLE_IOS_CLIENT_ID: optional,
  GOOGLE_WEB_CLIENT_ID: optional,
  GOOGLE_WEB_CLIENT_SECRET: optional,
});

/** Validated environment for sign-in. */
export type AuthEnv = z.infer<typeof authEnvSchema>;

/**
 * Parses and validates the sign-in variables. Provider variables are optional: a provider is
 * turned on only when the variables it needs are set. Empty values count as unset.
 *
 * @param source - The raw environment, usually `process.env`.
 * @returns The validated environment.
 * @throws ZodError when `BETTER_AUTH_SECRET` is missing or shorter than 32 characters, or a URL is malformed.
 */
export function loadAuthEnv(source: NodeJS.ProcessEnv): AuthEnv {
  return authEnvSchema.parse(source);
}
