import { randomBytes } from "node:crypto";
import { z } from "@hono/zod-openapi";
import { symmetricDecrypt, symmetricEncrypt } from "better-auth/crypto";
import { sql } from "kysely";
import {
  AppleTokenError,
  type AppleTokens,
  exchangeAppleAuthorizationCode,
  revokeAppleRefreshToken,
} from "../auth/apple.js";
import type { AppleConfig, Auth } from "../auth/auth.js";
import type { Db } from "../db.js";
import { requireSession, type SessionEnv, type SessionUser } from "../middleware/session.js";
import type { PhotoStore } from "../photos.js";
import type { Json, Profiles } from "../schema.js";
import {
  isReservedUsername,
  isValidUsername,
  normalizeUsername,
  suggestUsernames,
} from "../usernames.js";
import { createRouter, defineRoute, sessionResponses, sessionSecurity } from "./define-route.js";

const NAME_MAX = 50;
const PRONOUNS_MAX = 30;
const PHOTO_MAX_BYTES = 5 * 1024 * 1024;
const PHOTO_UPLOAD_TTL_SECONDS = 600;

const onboardingSteps = [
  "profile",
  "phone",
  "taste",
  "friends",
  "done",
] as const satisfies readonly NonNullable<Profiles["onboarding_step"]>[];

const OnboardingStepSchema = z.enum(onboardingSteps).openapi("OnboardingStep", {
  description:
    "Where onboarding resumes: `profile` (Make your profile), `phone`, `taste` (Pick your taste), `friends` (Add friends), or `done`.",
});

const MeSchema = z
  .object({
    id: z.uuid().openapi({ description: "The signed-in user's id." }),
    username: z.string().nullable().openapi({
      description: "The username, or null until the profile is made with `PUT /v1/me/username`.",
      example: "alex",
    }),
    name: z.string().openapi({
      description:
        "The display name. Before the profile is made, the name from Apple or Google (possibly empty), to prefill Make your profile.",
      example: "Alex Kim",
    }),
    pronouns: z.string().nullable().openapi({ description: "Display only.", example: "she/her" }),
    photoKey: z.string().nullable().openapi({
      description:
        "The profile photo's key, or null. A prefix, like a product's image key: load `<img>/<photoKey>/<width>.webp` with a width of 96, 240 or 480. Each is a square crop. A photo set moments ago may answer 404 for a second while it is resized.",
      example: "u/0193b0a0-0000-7000-8000-000000000000/3f2a9c1e5b7d4e8f9a0b1c2d3e4f5a6b",
    }),
    onboardingStep: OnboardingStepSchema,
  })
  .openapi("Me");

const NameSchema = z.string().trim().min(1).max(NAME_MAX);
const PronounsSchema = z.string().trim().min(1).max(PRONOUNS_MAX);

const PatchMeSchema = z
  .object({
    name: NameSchema.optional().openapi({
      description: `1–${NAME_MAX} characters after trimming.`,
    }),
    pronouns: PronounsSchema.nullable()
      .optional()
      .openapi({
        description: `1–${PRONOUNS_MAX} characters after trimming, or null to clear.`,
      }),
    photoKey: z.string().max(200).nullable().optional().openapi({
      description:
        "The `key` from `POST /v1/me/photo`, once the upload has finished, or null to remove the photo.",
    }),
    onboardingStep: OnboardingStepSchema.optional(),
  })
  .openapi("PatchMe");

const ProfileErrorSchema = z
  .object({ error: z.enum(["profile_required", "photo_not_found", "name_required"]) })
  .openapi("ProfileError");

const PutUsernameSchema = z
  .object({
    username: z.string().max(64).openapi({
      description:
        "3–20 characters from `a–z 0–9 . _`. Trimmed, a leading `@` dropped and lowercased before checking.",
      example: "alex",
    }),
    name: NameSchema.optional().openapi({
      description: `The display name, 1–${NAME_MAX} characters after trimming. Used only when this call makes the profile; required then if Apple or Google gave no name.`,
      example: "Alex Kim",
    }),
  })
  .openapi("PutUsername");

const UsernameErrorSchema = z
  .object({
    error: z.enum(["username_invalid", "username_taken"]),
    suggestions: z.array(z.string()).openapi({ description: "Up to 3 free usernames." }),
  })
  .openapi("UsernameError");

const photoContentTypes = ["image/jpeg", "image/png", "image/heic"] as const;

const PostPhotoSchema = z
  .object({
    contentType: z.enum(photoContentTypes),
    contentLength: z
      .number()
      .int()
      .min(1)
      .max(PHOTO_MAX_BYTES)
      .openapi({ description: `The file's exact size in bytes, at most ${PHOTO_MAX_BYTES}.` }),
  })
  .openapi("PostPhoto");

const PhotoUploadSchema = z
  .object({
    key: z
      .string()
      .openapi({ description: "Send this to `PATCH /v1/me` as `photoKey` after uploading." }),
    uploadUrl: z.url().openapi({ description: "Upload the file here." }),
    method: z.literal("PUT"),
    headers: z.record(z.string(), z.string()).openapi({
      description: "Headers to send with the upload exactly as given; they are signed.",
    }),
    expiresAt: z.iso.datetime().openapi({ description: "When `uploadUrl` stops working." }),
  })
  .openapi("PhotoUpload");

const PhotoUnavailableSchema = z
  .object({ error: z.literal("photo_unavailable") })
  .openapi("PhotoUnavailable");

const getMeRoute = defineRoute({
  method: "get",
  path: "/me",
  operationId: "getMe",
  tags: ["me"],
  summary: "Get the signed-in user",
  security: sessionSecurity,
  responses: {
    200: {
      description: "The signed-in user.",
      content: { "application/json": { schema: MeSchema } },
    },
    ...sessionResponses,
  },
});

const patchMeRoute = defineRoute({
  method: "patch",
  path: "/me",
  operationId: "patchMe",
  tags: ["me"],
  summary: "Edit the profile",
  description:
    "Changes only the fields sent. Needs a profile, so call `PUT /v1/me/username` first. Also records where onboarding resumes.",
  security: sessionSecurity,
  request: {
    body: { required: true, content: { "application/json": { schema: PatchMeSchema } } },
  },
  responses: {
    200: {
      description: "The updated user.",
      content: { "application/json": { schema: MeSchema } },
    },
    ...sessionResponses,
    409: {
      description: "There is no profile yet: set a username first.",
      content: { "application/json": { schema: ProfileErrorSchema } },
    },
    422: {
      description: "`photoKey` isn't one of this user's uploaded photos.",
      content: { "application/json": { schema: ProfileErrorSchema } },
    },
  },
});

const putUsernameRoute = defineRoute({
  method: "put",
  path: "/me/username",
  operationId: "putUsername",
  tags: ["me"],
  summary: "Set or change the username",
  description:
    "The first call makes the profile, with `name` or else the name from Apple or Google. A username can change any time (Q13); the old one is free for others at once.",
  security: sessionSecurity,
  request: {
    body: { required: true, content: { "application/json": { schema: PutUsernameSchema } } },
  },
  responses: {
    200: {
      description: "The user with the new username, on an existing profile.",
      content: { "application/json": { schema: MeSchema } },
    },
    201: {
      description: "The user, with the profile this call made.",
      content: { "application/json": { schema: MeSchema } },
    },
    ...sessionResponses,
    409: {
      description: "Someone else has the username, or it is reserved.",
      content: { "application/json": { schema: UsernameErrorSchema } },
    },
    422: {
      description:
        "The username breaks the rules (`username_invalid`), or this call would make the profile without a name (`name_required`): send `name`.",
      content: {
        "application/json": { schema: z.union([UsernameErrorSchema, ProfileErrorSchema]) },
      },
    },
  },
});

const postPhotoRoute = defineRoute({
  method: "post",
  path: "/me/photo",
  operationId: "postPhoto",
  tags: ["me"],
  summary: "Start a profile photo upload",
  description: `Returns a pre-signed URL that uploads one photo straight to the images bucket, valid for ${PHOTO_UPLOAD_TTL_SECONDS / 60} minutes. After the upload, set it with \`PATCH /v1/me\` and \`photoKey\`.`,
  security: sessionSecurity,
  request: {
    body: { required: true, content: { "application/json": { schema: PostPhotoSchema } } },
  },
  responses: {
    201: {
      description: "Where and how to upload.",
      content: { "application/json": { schema: PhotoUploadSchema } },
    },
    ...sessionResponses,
    503: {
      description: "Photo storage isn't configured.",
      content: { "application/json": { schema: PhotoUnavailableSchema } },
    },
  },
});

const AppleAuthorizationSchema = z
  .object({
    authorizationCode: z.string().min(1).openapi({
      description:
        "The one-time code from `ASAuthorizationAppleIDCredential.authorizationCode`, as UTF-8 text.",
    }),
  })
  .openapi("AppleAuthorization");

const AppleAuthorizationErrorSchema = z
  .object({
    error: z.enum([
      "no_apple_account",
      "invalid_authorization_code",
      "apple_account_mismatch",
      "apple_unavailable",
    ]),
  })
  .openapi("AppleAuthorizationError");

const postAppleAuthorizationRoute = defineRoute({
  method: "post",
  path: "/me/apple-authorization",
  operationId: "postAppleAuthorization",
  tags: ["me"],
  summary: "Store Apple's refresh token after Sign in with Apple",
  description:
    "Call right after signing in with Apple on iOS. The API exchanges the authorization code for Apple's refresh token and keeps it, encrypted, to revoke it when the account is deleted.",
  security: sessionSecurity,
  request: {
    body: { required: true, content: { "application/json": { schema: AppleAuthorizationSchema } } },
  },
  responses: {
    204: { description: "The refresh token is stored." },
    ...sessionResponses,
    409: {
      description: "The user didn't sign in with Apple.",
      content: { "application/json": { schema: AppleAuthorizationErrorSchema } },
    },
    422: {
      description:
        "Apple refused the code (it expired, was used already, or is for another app), or the code belongs to a different Apple account than the signed-in user's.",
      content: { "application/json": { schema: AppleAuthorizationErrorSchema } },
    },
    503: {
      description:
        "Sign in with Apple isn't configured, Apple refused our credentials, or Apple didn't answer in time.",
      content: { "application/json": { schema: AppleAuthorizationErrorSchema } },
    },
  },
});

const DeleteMeErrorSchema = z
  .object({ error: z.enum(["apple_unavailable", "photo_unavailable"]) })
  .openapi("DeleteMeError");

const DeleteMeMisconfiguredSchema = z
  .object({ error: z.literal("apple_misconfigured") })
  .openapi("DeleteMeMisconfigured");

const deleteMeRoute = defineRoute({
  method: "delete",
  path: "/me",
  operationId: "deleteMe",
  tags: ["me"],
  summary: "Delete the account",
  description:
    "Revokes Apple's refresh token for Sign in with Apple users, deletes the user and everything that belongs to them (profile, Tags, boards, friendships, friend requests, push tokens, phone hash, taste and sessions), then deletes every profile photo from the images bucket. The account stays when it answers `500` or `503`.",
  security: sessionSecurity,
  responses: {
    204: { description: "The account is gone, and the session with it." },
    ...sessionResponses,
    500: {
      description:
        "Sign in with Apple isn't configured on the server, or Apple refused our credentials, so the token can't be revoked (`apple_misconfigured`). Retrying won't help until we fix it.",
      content: { "application/json": { schema: DeleteMeMisconfiguredSchema } },
    },
    503: {
      description:
        "Apple didn't answer the revoke (`apple_unavailable`), or the profile has a photo and the images bucket isn't configured (`photo_unavailable`). Try again later.",
      content: { "application/json": { schema: DeleteMeErrorSchema } },
    },
  },
});

/** What the `/me` routes are built from. */
export interface MeRoutesDeps {
  db: Db;
  auth: Auth;
  apple: AppleConfig;
  /** Where profile photos go, or null when the images bucket isn't configured. */
  photos: PhotoStore | null;
}

type Me = z.infer<typeof MeSchema>;

async function loadMe(db: Db, user: SessionUser): Promise<Me> {
  const profile = await db
    .selectFrom("profiles")
    .select(["username", "name", "pronouns", "photo_key", "onboarding_step"])
    .where("user_id", "=", user.id)
    .executeTakeFirst();
  return {
    id: user.id,
    username: profile?.username ?? null,
    name: profile?.name ?? user.name,
    pronouns: profile?.pronouns ?? null,
    photoKey:
      profile?.photo_key && isOwnPhotoKey(user.id, profile.photo_key) ? profile.photo_key : null,
    onboardingStep: profile?.onboarding_step ?? "profile",
  };
}

/** The `jobs` kind that resizes an uploaded profile photo; the pipeline worker runs it. */
export const PROFILE_PHOTO_JOB_KIND = "profile_photo";

function isOwnPhotoKey(userId: string, key: string): boolean {
  return new RegExp(`^u/${userId}/[0-9a-f]{32}$`).test(key);
}

/**
 * Where the upload for a profile photo is stored. It is never served: `img` serves only the sizes.
 *
 * @param key - The photo's key, as in `profiles.photo_key`.
 * @returns `<key>/original`.
 */
export function photoOriginalKey(key: string): string {
  return `${key}/original`;
}

type AppleRevokeResult = "done" | "unavailable" | "misconfigured";

async function storedAppleRefreshToken(
  db: Db,
  auth: Auth,
  userId: string,
): Promise<string | undefined> {
  const account = await db
    .selectFrom("account")
    .select("refreshToken")
    .where("userId", "=", userId)
    .where("providerId", "=", "apple")
    .executeTakeFirst();
  if (!account?.refreshToken) return undefined;
  const context = await auth.$context;
  try {
    return await symmetricDecrypt({ key: context.secretConfig, data: account.refreshToken });
  } catch (error) {
    console.error("apple refresh token unreadable; deleting without revoke", {
      userId,
      name: error instanceof Error ? error.name : typeof error,
    });
    return undefined;
  }
}

async function revokeApple(
  db: Db,
  auth: Auth,
  apple: AppleConfig,
  userId: string,
): Promise<AppleRevokeResult> {
  const refreshToken = await storedAppleRefreshToken(db, auth, userId);
  if (refreshToken === undefined) return "done";
  const clientIds = [apple.bundleId, apple.serviceId].filter(
    (id): id is string => id !== undefined,
  );
  const { signingKey } = apple;
  if (!signingKey || clientIds.length === 0) {
    console.error("apple token revoke impossible: sign in with apple isn't configured", {
      userId,
    });
    return "misconfigured";
  }

  const outcomes = await Promise.all(
    clientIds.map((clientId) => revokeAppleRefreshToken(signingKey, clientId, refreshToken)),
  );
  if (outcomes.includes("misconfigured")) {
    console.error("apple token revoke refused our credentials", { userId });
    return "misconfigured";
  }
  if (outcomes.includes("unavailable")) return "unavailable";
  return "done";
}

function photoKeyPrefix(userId: string): string {
  return `u/${userId}/`;
}

function isUniqueViolation(error: unknown): boolean {
  return typeof error === "object" && error !== null && "code" in error && error.code === "23505";
}

/**
 * Routes for the signed-in user's account and profile: `GET` and `PATCH /v1/me`,
 * `DELETE /v1/me`, `PUT /v1/me/username`, `POST /v1/me/photo` and `POST /v1/me/apple-authorization`.
 * All need a session.
 *
 * @param deps - The database, the Better Auth instance, the Apple settings and the photo store.
 * @returns A router to mount under `/v1`.
 */
export function meRoutes({ db, auth, apple, photos }: MeRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/me", requireSession(auth));
  router.use("/me/*", requireSession(auth));

  return router
    .openapi(getMeRoute, async (c) => c.json(await loadMe(db, c.get("user")), 200))
    .openapi(patchMeRoute, async (c) => {
      const user = c.get("user");
      const body = c.req.valid("json");
      const profile = await db
        .selectFrom("profiles")
        .select("user_id")
        .where("user_id", "=", user.id)
        .executeTakeFirst();
      if (!profile) return c.json({ error: "profile_required" as const }, 409);

      if (typeof body.photoKey === "string") {
        if (!isOwnPhotoKey(user.id, body.photoKey) || !photos) {
          return c.json({ error: "photo_not_found" as const }, 422);
        }
        if (!(await photos.exists(photoOriginalKey(body.photoKey)))) {
          return c.json({ error: "photo_not_found" as const }, 422);
        }
      }

      const changes = {
        ...(body.name !== undefined ? { name: body.name } : {}),
        ...(body.pronouns !== undefined ? { pronouns: body.pronouns } : {}),
        ...(body.photoKey !== undefined ? { photo_key: body.photoKey } : {}),
        ...(body.onboardingStep !== undefined ? { onboarding_step: body.onboardingStep } : {}),
      };
      if (Object.keys(changes).length > 0) {
        await db.transaction().execute(async (trx) => {
          await trx.updateTable("profiles").set(changes).where("user_id", "=", user.id).execute();
          if (typeof body.photoKey === "string") {
            await trx
              .insertInto("jobs")
              .values({
                kind: PROFILE_PHOTO_JOB_KIND,
                payload: sql<Json>`jsonb_build_object('key', ${body.photoKey}::text)`,
              })
              .execute();
          }
        });
      }
      return c.json(await loadMe(db, user), 200);
    })
    .openapi(deleteMeRoute, async (c) => {
      const userId = c.get("user").id;
      if (!photos) {
        const profile = await db
          .selectFrom("profiles")
          .select("photo_key")
          .where("user_id", "=", userId)
          .executeTakeFirst();
        if (profile?.photo_key) return c.json({ error: "photo_unavailable" as const }, 503);
      }
      const revoke = await revokeApple(db, auth, apple, userId);
      if (revoke === "misconfigured") {
        return c.json({ error: "apple_misconfigured" as const }, 500);
      }
      if (revoke === "unavailable") {
        return c.json({ error: "apple_unavailable" as const }, 503);
      }
      await db.deleteFrom("user").where("id", "=", userId).execute();
      if (photos) {
        try {
          await photos.deletePrefix(photoKeyPrefix(userId));
        } catch (error) {
          console.error("profile photo deletion failed after account deletion", {
            userId,
            name: error instanceof Error ? error.name : typeof error,
          });
        }
      }
      return c.body(null, 204);
    })
    .openapi(putUsernameRoute, async (c) => {
      const user = c.get("user");
      const body = c.req.valid("json");
      const username = normalizeUsername(body.username);
      if (!isValidUsername(username)) {
        const suggestions = await suggestUsernames(db, username, body.name ?? user.name);
        return c.json({ error: "username_invalid" as const, suggestions }, 422);
      }

      const existing = await db
        .selectFrom("profiles")
        .select("user_id")
        .where("user_id", "=", user.id)
        .executeTakeFirst();
      const name = body.name ?? user.name.trim().slice(0, NAME_MAX);
      if (!existing && name.length === 0) {
        return c.json({ error: "name_required" as const }, 422);
      }
      if (isReservedUsername(username)) {
        const suggestions = await suggestUsernames(db, username, name);
        return c.json({ error: "username_taken" as const, suggestions }, 409);
      }

      try {
        await db
          .insertInto("profiles")
          .values({
            user_id: user.id,
            username,
            name,
            username_changed_at: new Date(),
          })
          .onConflict((oc) =>
            oc
              .column("user_id")
              .doUpdateSet({ username, username_changed_at: new Date() })
              .where(sql<boolean>`profiles.username::text <> excluded.username::text`),
          )
          .execute();
      } catch (error) {
        if (!isUniqueViolation(error)) throw error;
        const suggestions = await suggestUsernames(db, username, name);
        return c.json({ error: "username_taken" as const, suggestions }, 409);
      }
      return c.json(await loadMe(db, user), existing ? 200 : 201);
    })
    .openapi(postPhotoRoute, async (c) => {
      if (!photos) return c.json({ error: "photo_unavailable" as const }, 503);
      const { contentType, contentLength } = c.req.valid("json");
      const key = `u/${c.get("user").id}/${randomBytes(16).toString("hex")}`;
      const upload = await photos.presignUpload(
        photoOriginalKey(key),
        contentType,
        contentLength,
        PHOTO_UPLOAD_TTL_SECONDS,
      );
      return c.json(
        {
          key,
          uploadUrl: upload.url,
          method: "PUT" as const,
          headers: upload.headers,
          expiresAt: new Date(Date.now() + PHOTO_UPLOAD_TTL_SECONDS * 1000).toISOString(),
        },
        201,
      );
    })
    .openapi(postAppleAuthorizationRoute, async (c) => {
      const userId = c.get("user").id;
      const account = await db
        .selectFrom("account")
        .select(["id", "accountId"])
        .where("userId", "=", userId)
        .where("providerId", "=", "apple")
        .executeTakeFirst();
      if (!account) return c.json({ error: "no_apple_account" as const }, 409);
      if (!apple.bundleId || !apple.signingKey) {
        return c.json({ error: "apple_unavailable" as const }, 503);
      }

      let tokens: AppleTokens;
      try {
        tokens = await exchangeAppleAuthorizationCode(
          apple.signingKey,
          apple.bundleId,
          c.req.valid("json").authorizationCode,
        );
      } catch (error) {
        if (error instanceof AppleTokenError && error.code === "invalid_grant") {
          return c.json({ error: "invalid_authorization_code" as const }, 422);
        }
        console.error(
          "apple authorization code exchange failed",
          error instanceof AppleTokenError
            ? { status: error.status, code: error.code }
            : { name: error instanceof Error ? error.name : typeof error },
        );
        return c.json({ error: "apple_unavailable" as const }, 503);
      }

      if (tokens.subject !== account.accountId) {
        return c.json({ error: "apple_account_mismatch" as const }, 422);
      }

      const context = await auth.$context;
      await db
        .updateTable("account")
        .set({
          refreshToken: await symmetricEncrypt({
            key: context.secretConfig,
            data: tokens.refreshToken,
          }),
          updatedAt: new Date(),
        })
        .where("id", "=", account.id)
        .execute();
      return c.body(null, 204);
    });
}
