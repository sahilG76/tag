import { z } from "@hono/zod-openapi";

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

/** The columns {@link toUserCard} reads, selected from `profiles`. */
export const userCardColumns = [
  "profiles.user_id",
  "profiles.username",
  "profiles.name",
  "profiles.photo_key",
] as const;

/**
 * Shapes a `profiles` row as a {@link UserCardSchema}.
 *
 * @param row - A row with {@link userCardColumns}.
 * @returns The user card.
 */
export function toUserCard(row: {
  user_id: string;
  username: string;
  name: string;
  photo_key: string | null;
}): z.infer<typeof UserCardSchema> {
  return { id: row.user_id, username: row.username, name: row.name, photoKey: row.photo_key };
}
