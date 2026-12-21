import { z } from "@hono/zod-openapi";
import { sql } from "kysely";
import type { Auth } from "../auth/auth.js";
import type { Db } from "../db.js";
import { friendshipPair } from "../friends.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import { createRouter, defineRoute, sessionResponses, sessionSecurity } from "./define-route.js";
import { FriendSchema, toUserCard, userCardColumns } from "./user-card.js";

const FriendsSchema = z
  .object({
    friends: z.array(FriendSchema).openapi({ description: "Every friend, by name." }),
  })
  .openapi("Friends");

const getFriendsRoute = defineRoute({
  method: "get",
  path: "/friends",
  operationId: "getFriends",
  tags: ["friends"],
  summary: "List your friends",
  security: sessionSecurity,
  responses: {
    200: {
      description: "Your friends.",
      content: { "application/json": { schema: FriendsSchema } },
    },
    ...sessionResponses,
  },
});

const deleteFriendRoute = defineRoute({
  method: "delete",
  path: "/friends/{userId}",
  operationId: "deleteFriend",
  tags: ["friends"],
  summary: "Unfriend someone",
  description:
    "Silent: the other person isn't told. Each of you loses access to the other's friends-visible boards at once. Succeeds when you weren't friends.",
  security: sessionSecurity,
  request: {
    params: z.object({
      userId: z.uuid().openapi({ param: { name: "userId", in: "path" } }),
    }),
  },
  responses: {
    204: { description: "You're no longer friends." },
    ...sessionResponses,
  },
});

/** What the friends routes are built from. */
export interface FriendRoutesDeps {
  db: Db;
  auth: Auth;
}

/**
 * Routes for `GET /v1/friends` and `DELETE /v1/friends/{userId}` (Tech Spec §5.3). Both need a
 * session.
 *
 * @param deps - The database and the Better Auth instance.
 * @returns A router to mount under `/v1`.
 */
export function friendRoutes({ db, auth }: FriendRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/friends", requireSession(auth));
  router.use("/friends/*", requireSession(auth));

  return router
    .openapi(getFriendsRoute, async (c) => {
      const viewerId = c.get("user").id;
      const rows = await db
        .selectFrom("friendships")
        .innerJoin("profiles", (join) =>
          join.on((eb) =>
            eb.or([
              eb.and([
                eb("friendships.user_a", "=", viewerId),
                eb("profiles.user_id", "=", eb.ref("friendships.user_b")),
              ]),
              eb.and([
                eb("friendships.user_b", "=", viewerId),
                eb("profiles.user_id", "=", eb.ref("friendships.user_a")),
              ]),
            ]),
          ),
        )
        .select([...userCardColumns, "profiles.pronouns"])
        .orderBy(sql`lower(profiles.name)`)
        .orderBy("profiles.username")
        .execute();
      const friends = rows.map((row) => ({ ...toUserCard(row), pronouns: row.pronouns }));
      return c.json({ friends }, 200);
    })
    .openapi(deleteFriendRoute, async (c) => {
      const { user_a, user_b } = friendshipPair(c.get("user").id, c.req.valid("param").userId);
      await db
        .deleteFrom("friendships")
        .where("user_a", "=", user_a)
        .where("user_b", "=", user_b)
        .execute();
      return c.body(null, 204);
    });
}
