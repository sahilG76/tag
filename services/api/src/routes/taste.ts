import { z } from "@hono/zod-openapi";
import { sql } from "kysely";
import type { Auth } from "../auth/auth.js";
import type { Db } from "../db.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import { rankingConfig } from "../ranking-config.js";
import { replaceTastePicks } from "../taste.js";
import { createRouter, defineRoute, sessionResponses, sessionSecurity } from "./define-route.js";

/** Fewest distinct picks `PUT /me/taste` accepts, styles and categories together (Q1). */
export const MIN_TASTE_PICKS = 5;

const SEED_SCORE = rankingConfig.taste.seedScore;

const departments = ["men", "women", "unisex"] as const;

const OnboardingLabelSchema = z
  .object({
    id: z.uuid(),
    slug: z.string().openapi({ example: "minimal" }),
    name: z.string().openapi({ example: "Minimal" }),
    kind: z.enum(["style", "category"]),
  })
  .openapi("OnboardingLabel");

const OnboardingLabelsSchema = z
  .object({
    labels: z
      .array(OnboardingLabelSchema)
      .openapi({ description: "The labels to pick from, in the order to show them." }),
  })
  .openapi("OnboardingLabels");

const getOnboardingLabelsRoute = defineRoute({
  method: "get",
  path: "/onboarding/labels",
  operationId: "getOnboardingLabels",
  tags: ["onboarding"],
  summary: "List the labels for Pick your taste",
  security: sessionSecurity,
  responses: {
    200: {
      description: "The onboarding list's visible labels, in order.",
      content: { "application/json": { schema: OnboardingLabelsSchema } },
    },
    ...sessionResponses,
  },
});

const TasteSchema = z
  .object({
    labelIds: z
      .array(z.uuid())
      .max(100)
      .openapi({
        description: `Picked label ids from \`GET /v1/onboarding/labels\`: at least ${MIN_TASTE_PICKS} distinct, with at least one style and one category. Replaces earlier picks.`,
      }),
    browseLean: z.array(z.enum(departments)).min(1).nullable().optional().openapi({
      description:
        'The departments picked under "What do you usually browse?". Explore shows only products in these, unisex ones and ones with no department. Null or missing means everything, and clears an earlier choice.',
    }),
  })
  .openapi("Taste");

const SavedTasteSchema = z
  .object({
    labelIds: z.array(z.uuid()).openapi({
      description:
        "The picked label ids, in the order of `GET /v1/onboarding/labels`. Picks that are no longer on that list are left out, so there can be fewer than were saved. Empty before the first save.",
    }),
    browseLean: z
      .array(z.enum(departments))
      .nullable()
      .openapi({ description: "The departments Explore is limited to, null for everything." }),
  })
  .openapi("SavedTaste");

const getTasteRoute = defineRoute({
  method: "get",
  path: "/me/taste",
  operationId: "getTaste",
  tags: ["me"],
  summary: "Read your taste picks and browse choice",
  security: sessionSecurity,
  responses: {
    200: {
      description: "The current picks and browse choice.",
      content: { "application/json": { schema: SavedTasteSchema } },
    },
    ...sessionResponses,
  },
});

const TasteErrorSchema = z
  .object({
    error: z.enum([
      "profile_required",
      "unknown_label",
      "too_few_picks",
      "no_style_picked",
      "no_category_picked",
    ]),
  })
  .openapi("TasteError");

const putTasteRoute = defineRoute({
  method: "put",
  path: "/me/taste",
  operationId: "putTaste",
  tags: ["onboarding"],
  summary: "Save taste picks and the browse choice",
  description: `Saves the picks and the browse choice, in onboarding or later. Each newly picked label adds ${SEED_SCORE} to its score in the taste vector, each label no longer picked loses what is left of the ${SEED_SCORE} it added, and labels picked both times keep their score. What Tags have added stays.`,
  security: sessionSecurity,
  request: {
    body: { required: true, content: { "application/json": { schema: TasteSchema } } },
  },
  responses: {
    204: { description: "The picks and browse choice are saved." },
    ...sessionResponses,
    409: {
      description: "The user has no profile yet: make the profile first.",
      content: { "application/json": { schema: TasteErrorSchema } },
    },
    422: {
      description: `A label isn't on the onboarding list, there are fewer than ${MIN_TASTE_PICKS} distinct picks, or no style or no category is picked.`,
      content: { "application/json": { schema: TasteErrorSchema } },
    },
  },
});

type TasteError = z.infer<typeof TasteErrorSchema>["error"];

function onboardingLabels(db: Db) {
  return db
    .selectFrom("onboarding_labels")
    .innerJoin("labels", "labels.id", "onboarding_labels.label_id")
    .where("labels.status", "=", "visible");
}

function checkPicks(
  labelIds: string[],
  kinds: Map<string, "style" | "category">,
): TasteError | null {
  const picked = labelIds.map((id) => kinds.get(id));
  if (picked.includes(undefined)) return "unknown_label";
  if (picked.length < MIN_TASTE_PICKS) return "too_few_picks";
  if (!picked.includes("style")) return "no_style_picked";
  if (!picked.includes("category")) return "no_category_picked";
  return null;
}

/** What the taste routes are built from. */
export interface TasteRoutesDeps {
  db: Db;
  auth: Auth;
}

/**
 * Routes for `GET /v1/onboarding/labels` and `GET` and `PUT /v1/me/taste`, for onboarding's Pick
 * your taste step and editing it later (Tech Spec §6.1). All need a session.
 *
 * @param deps - The database and the Better Auth instance.
 * @returns A router to mount under `/v1`.
 */
export function tasteRoutes({ db, auth }: TasteRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/onboarding/*", requireSession(auth));
  router.use("/me/taste", requireSession(auth));

  return router
    .openapi(getOnboardingLabelsRoute, async (c) => {
      const labels = await onboardingLabels(db)
        .select(["labels.id", "labels.slug", "labels.name", "labels.kind"])
        .orderBy("onboarding_labels.position")
        .execute();
      return c.json({ labels }, 200);
    })
    .openapi(getTasteRoute, async (c) => {
      const userId = c.get("user").id;
      const picks = await onboardingLabels(db)
        .innerJoin("taste_picks", "taste_picks.label_id", "labels.id")
        .select("labels.id")
        .where("taste_picks.user_id", "=", userId)
        .orderBy("onboarding_labels.position")
        .execute();
      const profile = await db
        .selectFrom("profiles")
        .select("browse_lean")
        .where("user_id", "=", userId)
        .executeTakeFirst();
      const lean = profile?.browse_lean;
      const browseLean = lean
        ? departments.filter((department) => lean.includes(department))
        : null;
      return c.json({ labelIds: picks.map((pick) => pick.id), browseLean }, 200);
    })
    .openapi(putTasteRoute, async (c) => {
      const userId = c.get("user").id;
      const body = c.req.valid("json");
      const labelIds = [...new Set(body.labelIds)];
      const browseLean = body.browseLean ? [...new Set(body.browseLean)].sort() : null;

      const known =
        labelIds.length === 0
          ? []
          : await onboardingLabels(db)
              .select(["labels.id", "labels.kind"])
              .where("labels.id", "in", labelIds)
              .execute();
      const error = checkPicks(labelIds, new Map(known.map((label) => [label.id, label.kind])));
      if (error) return c.json({ error }, 422);

      const saved = await db.transaction().execute(async (trx) => {
        await trx
          .deleteFrom("feed_snapshots")
          .where("user_id", "=", userId)
          .where((eb) =>
            eb.exists(
              eb
                .selectFrom("profiles")
                .select("user_id")
                .where("user_id", "=", userId)
                .where(sql<boolean>`browse_lean is distinct from ${sql.val(browseLean)}::text[]`),
            ),
          )
          .execute();
        const profile = await trx
          .updateTable("profiles")
          .set({ browse_lean: browseLean })
          .where("user_id", "=", userId)
          .returning("user_id")
          .executeTakeFirst();
        if (!profile) return false;
        await replaceTastePicks(trx, userId, labelIds);
        return true;
      });
      if (!saved) return c.json({ error: "profile_required" as const }, 409);
      return c.body(null, 204);
    });
}
