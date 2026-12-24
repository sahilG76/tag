import { z } from "@hono/zod-openapi";
import type { ProfileCard } from "../authz.js";

const photoKeyDescription =
  "The profile photo's key, or null. Load `<img>/<photoKey>/<width>.webp` with a width of 96, 240 or 480.";

/** What anyone signed in may see of another user (Tech Spec §5.4): name, username and photo. */
export const UserCardSchema = z
  .object({
    id: z.uuid(),
    username: z.string().openapi({ example: "maya" }),
    name: z.string().openapi({ example: "Maya Chen" }),
    photoKey: z.string().nullable().openapi({ description: photoKeyDescription }),
  })
  .openapi("UserCard");

/** A friend, who also sees pronouns when set. */
export const FriendSchema = UserCardSchema.extend({
  pronouns: z.string().nullable().openapi({ description: "Display only.", example: "she/her" }),
}).openapi("Friend");

/**
 * Shapes a profile card as a {@link UserCardSchema}.
 *
 * @param card - The card from `authz.ts`.
 * @returns The user card.
 */
export function toUserCard(card: ProfileCard): z.infer<typeof UserCardSchema> {
  return { id: card.userId, username: card.username, name: card.name, photoKey: card.photoKey };
}
