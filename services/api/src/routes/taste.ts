import { z } from "@hono/zod-openapi";
import type { Auth } from "../auth/auth.js";
import type { Db } from "../db.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import { rankingConfig } from "../ranking-config.js";
import { lockTaste } from "../taste.js";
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
        'The departments picked under "What do you usually browse?". Null or missing means no lean, and clears an earlier one.',
    }),
  })
  .openapi("Taste");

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
  summary: "Save taste picks and the browse lean",
  description: `Saves Pick your taste. Each newly picked label adds ${SEED_SCORE} to its score in the taste vector, and each label no longer picked loses ${SEED_SCORE}; labels picked both times keep their score.`,
  security: sessionSecurity,
  request: {
    body: { required: true, content: { "application/json": { schema: TasteSchema } } },
  },
  responses: {
    204: { description: "The picks and lean are saved." },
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
 * Routes for `GET /v1/onboarding/labels` and `PUT /v1/me/taste`, onboarding's Pick your taste step
 * (Tech Spec §6.1). Both need a session.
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
        const profile = await trx
          .updateTable("profiles")
          .set({ browse_lean: browseLean })
          .where("user_id", "=", userId)
          .returning("user_id")
          .executeTakeFirst();
        if (!profile) return false;
        await lockTaste(trx, userId);

        const dropped = await trx
          .deleteFrom("taste_picks")
          .where("user_id", "=", userId)
          .where("label_id", "not in", labelIds)
          .returning("label_id")
          .execute();
        const added = await trx
          .insertInto("taste_picks")
          .values(labelIds.map((label_id) => ({ user_id: userId, label_id })))
          .onConflict((oc) => oc.columns(["user_id", "label_id"]).doNothing())
          .returning("label_id")
          .execute();
        if (dropped.length > 0) {
          await trx
            .updateTable("user_taste")
            .set((eb) => ({ score: eb("score", "-", SEED_SCORE) }))
            .where("user_id", "=", userId)
            .where("dim", "=", "label")
            .where(
              "dim_id",
              "in",
              dropped.map((pick) => pick.label_id),
            )
            .execute();
        }
        if (added.length > 0) {
          await trx
            .insertInto("user_taste")
            .values(
              added.map((pick) => ({
                user_id: userId,
                dim: "label" as const,
                dim_id: pick.label_id,
                score: SEED_SCORE,
              })),
            )
            .onConflict((oc) =>
              oc
                .columns(["user_id", "dim", "dim_id"])
                .doUpdateSet((eb) => ({ score: eb("user_taste.score", "+", SEED_SCORE) })),
            )
            .execute();
        }
        return true;
      });
      if (!saved) return c.json({ error: "profile_required" as const }, 409);
      return c.body(null, 204);
    });
}
