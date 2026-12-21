import { type ExpressionBuilder, sql } from "kysely";
import type { Database, Db } from "./db.js";

/**
 * How the viewer stands to another user in the friend request flow (Product Spec §3):
 * `requested` when the viewer's latest request is open or was silently declined, `incoming` when
 * the other user's request waits on the viewer.
 */
export type Connection =
  | { status: "none" }
  | { status: "friend" }
  | { status: "requested"; requestId: string }
  | { status: "incoming"; requestId: string };

/**
 * A condition that holds for profiles other people may find and send requests to: those whose
 * owner finished Make your profile. A profile row exists from the moment a username is claimed,
 * but until onboarding moves past the `profile` step its name and photo may still be placeholders.
 *
 * @returns A `where` condition for queries over `profiles`.
 */
export function findableProfile() {
  return (eb: ExpressionBuilder<Database, "profiles">) =>
    eb.and([
      eb("profiles.onboarding_step", "is not", null),
      eb("profiles.onboarding_step", "<>", "profile"),
    ]);
}

/**
 * The friendship row of a pair, in the stored order (`user_a < user_b`).
 *
 * @param a - One user.
 * @param b - The other user.
 * @returns The pair as `user_a` and `user_b`.
 */
export function friendshipPair(a: string, b: string) {
  const [user_a, user_b] = a < b ? [a, b] : [b, a];
  return { user_a, user_b };
}

/**
 * How the viewer stands to each of the given users. Only the latest request of each pair counts,
 * so a request that was accepted and later unfriended, or cancelled, leaves the pair at `none`.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @param userIds - The other users.
 * @returns Each user's connection, keyed by user id. Every id in `userIds` has an entry.
 */
export async function connectionsTo(
  db: Db,
  viewerId: string,
  userIds: string[],
): Promise<Map<string, Connection>> {
  const connections = new Map<string, Connection>(
    userIds.map((id) => [id, { status: "none" as const }]),
  );
  if (userIds.length === 0) return connections;

  const low = sql`least(friend_requests.from_id, friend_requests.to_id)`;
  const high = sql`greatest(friend_requests.from_id, friend_requests.to_id)`;
  const [friends, latest] = await Promise.all([
    db
      .selectFrom("friendships")
      .select(["user_a", "user_b"])
      .where((eb) =>
        eb.or([
          eb.and([eb("user_a", "=", viewerId), eb("user_b", "in", userIds)]),
          eb.and([eb("user_b", "=", viewerId), eb("user_a", "in", userIds)]),
        ]),
      )
      .execute(),
    db
      .selectFrom("friend_requests")
      .distinctOn([low, high])
      .select(["id", "from_id", "to_id", "status"])
      .where((eb) =>
        eb.or([
          eb.and([eb("from_id", "=", viewerId), eb("to_id", "in", userIds)]),
          eb.and([eb("to_id", "=", viewerId), eb("from_id", "in", userIds)]),
        ]),
      )
      .orderBy(low)
      .orderBy(high)
      .orderBy("created_at", "desc")
      .orderBy("id", "desc")
      .execute(),
  ]);

  for (const request of latest) {
    const sent = request.from_id === viewerId;
    if (sent && (request.status === "pending" || request.status === "declined")) {
      connections.set(request.to_id, { status: "requested", requestId: request.id });
    } else if (!sent && request.status === "pending") {
      connections.set(request.from_id, { status: "incoming", requestId: request.id });
    }
  }
  for (const row of friends) {
    connections.set(row.user_a === viewerId ? row.user_b : row.user_a, { status: "friend" });
  }
  return connections;
}
