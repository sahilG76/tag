import { z } from "@hono/zod-openapi";
import { sql } from "kysely";
import type { Auth } from "../auth/auth.js";
import { profileCardColumns, toProfileCard } from "../authz.js";
import type { Db } from "../db.js";
import { connectionsTo, findableProfile, friendshipPair } from "../friends.js";
import { inviterProfile } from "../invites.js";
import { requireSession, type SessionEnv } from "../middleware/session.js";
import type { FixedWindowLimiter } from "../rate-limit.js";
import { normalizeUsername } from "../usernames.js";
import {
  createRouter,
  defineRoute,
  RateLimitedSchema,
  sessionResponses,
  sessionSecurity,
} from "./define-route.js";
import { FriendSchema, toUserCard, UserCardSchema } from "./user-card.js";

const FriendRequestSchema = z
  .object({
    id: z.uuid(),
    user: UserCardSchema.openapi({
      description: "The other person: the recipient of a request you sent, or its sender.",
    }),
    createdAt: z.iso.datetime(),
  })
  .openapi("FriendRequest");

const FriendRequestsSchema = z
  .object({
    incoming: z.array(FriendRequestSchema).openapi({
      description: "Requests waiting on you to accept or decline, newest first.",
    }),
    outgoing: z.array(FriendRequestSchema).openapi({
      description:
        "Requests you sent that show as Requested, newest first. A declined request stays here: declines are silent.",
    }),
  })
  .openapi("FriendRequests");

const PostFriendRequestSchema = z
  .object({
    username: z.string().max(64).optional().openapi({ example: "maya" }),
    userId: z.uuid().optional(),
    inviteCode: z.string().max(64).optional().openapi({
      description: "The code of an invite they shared.",
      example: "h7Kq2mVx9RtB4nWcY8sLpD",
    }),
  })
  .refine(
    (body) =>
      [body.username, body.userId, body.inviteCode].filter((value) => value !== undefined)
        .length === 1,
    { message: "Give exactly one of username, userId and inviteCode." },
  )
  .openapi("PostFriendRequest", {
    description: "Who to ask: exactly one of `username`, `userId` and `inviteCode`.",
  });

const FriendRequestErrorSchema = z
  .object({
    error: z.enum([
      "profile_required",
      "user_not_found",
      "cannot_add_self",
      "already_friends",
      "request_received",
      "request_not_found",
    ]),
    requestId: z.uuid().optional().openapi({
      description: "With `request_received`: their request, to accept instead.",
    }),
  })
  .openapi("FriendRequestError");

const AcceptedSchema = z.object({ friend: FriendSchema }).openapi("FriendRequestAccepted");

const requestIdParams = z.object({
  id: z.uuid().openapi({ param: { name: "id", in: "path" } }),
});

const notFound = {
  description: "No such request is waiting on you.",
  content: { "application/json": { schema: FriendRequestErrorSchema } },
} as const;

const getFriendRequestsRoute = defineRoute({
  method: "get",
  path: "/friend-requests",
  operationId: "getFriendRequests",
  tags: ["friends"],
  summary: "List open friend requests",
  security: sessionSecurity,
  responses: {
    200: {
      description: "Requests to you and from you.",
      content: { "application/json": { schema: FriendRequestsSchema } },
    },
    ...sessionResponses,
  },
});

const postFriendRequestRoute = defineRoute({
  method: "post",
  path: "/friend-requests",
  operationId: "postFriendRequest",
  tags: ["friends"],
  summary: "Send a friend request",
  description:
    "Sends a request by username, user id or invite code. One open request per pair: asking again while yours shows as Requested returns it unchanged. Rate-limited per user.",
  security: sessionSecurity,
  request: {
    body: { required: true, content: { "application/json": { schema: PostFriendRequestSchema } } },
  },
  responses: {
    200: {
      description: "Your earlier request still shows as Requested.",
      content: { "application/json": { schema: FriendRequestSchema } },
    },
    201: {
      description: "The request is sent.",
      content: { "application/json": { schema: FriendRequestSchema } },
    },
    ...sessionResponses,
    404: {
      description: "Nobody with that username, id or invite code has finished making a profile.",
      content: { "application/json": { schema: FriendRequestErrorSchema } },
    },
    409: {
      description:
        "You haven't finished making your profile (`profile_required`), you're already friends (`already_friends`), or they've already asked you (`request_received`, with its id).",
      content: { "application/json": { schema: FriendRequestErrorSchema } },
    },
    422: {
      description: "The request is to yourself.",
      content: { "application/json": { schema: FriendRequestErrorSchema } },
    },
    429: {
      description: "Too many requests sent: wait `retryAfter` seconds.",
      content: { "application/json": { schema: RateLimitedSchema } },
    },
  },
});

const acceptRoute = defineRoute({
  method: "post",
  path: "/friend-requests/{id}/accept",
  operationId: "acceptFriendRequest",
  tags: ["friends"],
  summary: "Accept a friend request sent to you",
  security: sessionSecurity,
  request: { params: requestIdParams },
  responses: {
    200: {
      description: "You're now friends.",
      content: { "application/json": { schema: AcceptedSchema } },
    },
    ...sessionResponses,
    404: notFound,
  },
});

const declineRoute = defineRoute({
  method: "post",
  path: "/friend-requests/{id}/decline",
  operationId: "declineFriendRequest",
  tags: ["friends"],
  summary: "Decline a friend request sent to you",
  description: "Silent: the sender keeps seeing Requested.",
  security: sessionSecurity,
  request: { params: requestIdParams },
  responses: {
    204: { description: "Declined. It no longer shows for you." },
    ...sessionResponses,
    404: notFound,
  },
});

const cancelRoute = defineRoute({
  method: "delete",
  path: "/friend-requests/{id}",
  operationId: "cancelFriendRequest",
  tags: ["friends"],
  summary: "Cancel a friend request you sent",
  description: "Works while it shows as Requested, including after a silent decline.",
  security: sessionSecurity,
  request: { params: requestIdParams },
  responses: {
    204: { description: "Cancelled. They show as Add again." },
    ...sessionResponses,
    404: {
      description: "No request of yours shows as Requested with that id.",
      content: { "application/json": { schema: FriendRequestErrorSchema } },
    },
  },
});

type FriendRequest = z.infer<typeof FriendRequestSchema>;

function requestsWithUsers(db: Db, userColumn: "from_id" | "to_id") {
  return db
    .selectFrom("friend_requests")
    .innerJoin("profiles", (join) =>
      join.onRef(
        "profiles.user_id",
        "=",
        userColumn === "from_id" ? "friend_requests.from_id" : "friend_requests.to_id",
      ),
    )
    .where(findableProfile())
    .select([
      "friend_requests.id",
      sql<Date>`friend_requests.created_at`.as("created_at"),
      ...profileCardColumns,
    ])
    .orderBy("friend_requests.created_at", "desc")
    .orderBy("friend_requests.id", "desc");
}

function toFriendRequest(row: {
  id: string;
  created_at: Date;
  user_id: string;
  username: string;
  name: string;
  photo_key: string | null;
}): FriendRequest {
  return {
    id: row.id,
    user: toUserCard(toProfileCard(row)),
    createdAt: row.created_at.toISOString(),
  };
}

/** What the friend request routes are built from. */
export interface FriendRequestRoutesDeps {
  db: Db;
  auth: Auth;
  /** Limits requests sent, keyed by user id. */
  limiter: FixedWindowLimiter;
}

/**
 * Routes for `/v1/friend-requests`: list, send, accept, decline and cancel (Tech Spec §5.3,
 * Product Spec §3). All need a session.
 *
 * @param deps - The database, the Better Auth instance and the limiter for sending.
 * @returns A router to mount under `/v1`.
 */
export function friendRequestRoutes({ db, auth, limiter }: FriendRequestRoutesDeps) {
  const router = createRouter<SessionEnv>();
  router.use("/friend-requests", requireSession(auth));
  router.use("/friend-requests/*", requireSession(auth));

  async function sentRequest(viewerId: string, requestId: string) {
    const row = await requestsWithUsers(db, "to_id")
      .where("friend_requests.id", "=", requestId)
      .where("friend_requests.from_id", "=", viewerId)
      .executeTakeFirstOrThrow();
    return toFriendRequest(row);
  }

  return router
    .openapi(getFriendRequestsRoute, async (c) => {
      const viewerId = c.get("user").id;
      const [incoming, sent] = await Promise.all([
        requestsWithUsers(db, "from_id")
          .where("friend_requests.to_id", "=", viewerId)
          .where("friend_requests.status", "=", "pending")
          .execute(),
        requestsWithUsers(db, "to_id")
          .where("friend_requests.from_id", "=", viewerId)
          .where("friend_requests.status", "in", ["pending", "declined"])
          .execute(),
      ]);
      const connections = await connectionsTo(
        db,
        viewerId,
        sent.map((row) => row.user_id),
      );
      const outgoing = sent.filter((row) => {
        const connection = connections.get(row.user_id);
        return connection?.status === "requested" && connection.requestId === row.id;
      });
      return c.json(
        { incoming: incoming.map(toFriendRequest), outgoing: outgoing.map(toFriendRequest) },
        200,
      );
    })
    .openapi(postFriendRequestRoute, async (c) => {
      const viewerId = c.get("user").id;
      const limit = limiter.take(viewerId);
      if (!limit.ok) {
        c.header("Retry-After", String(limit.retryAfterSeconds));
        return c.json({ error: "rate_limited" as const, retryAfter: limit.retryAfterSeconds }, 429);
      }

      const sender = await db
        .selectFrom("profiles")
        .select("user_id")
        .where("user_id", "=", viewerId)
        .where(findableProfile())
        .executeTakeFirst();
      if (!sender) return c.json({ error: "profile_required" as const }, 409);

      const body = c.req.valid("json");
      const candidates =
        body.inviteCode !== undefined
          ? inviterProfile(db, body.inviteCode)
          : db
              .selectFrom("profiles")
              .where(findableProfile())
              .where((eb) =>
                body.userId !== undefined
                  ? eb("user_id", "=", body.userId)
                  : eb("username", "=", normalizeUsername(body.username ?? "")),
              );
      const target = await candidates.select("profiles.user_id").executeTakeFirst();
      if (!target) return c.json({ error: "user_not_found" as const }, 404);
      if (target.user_id === viewerId) return c.json({ error: "cannot_add_self" as const }, 422);

      const toId = target.user_id;
      for (let attempt = 0; attempt < 2; attempt++) {
        const connection = (await connectionsTo(db, viewerId, [toId])).get(toId);
        if (connection?.status === "friend") {
          return c.json({ error: "already_friends" as const }, 409);
        }
        if (connection?.status === "incoming") {
          return c.json(
            { error: "request_received" as const, requestId: connection.requestId },
            409,
          );
        }
        if (connection?.status === "requested") {
          return c.json(await sentRequest(viewerId, connection.requestId), 200);
        }
        const created = await db
          .insertInto("friend_requests")
          .values({ from_id: viewerId, to_id: toId })
          .onConflict((oc) => oc.doNothing())
          .returning("id")
          .executeTakeFirst();
        if (created) return c.json(await sentRequest(viewerId, created.id), 201);
      }
      throw new Error("friend request kept conflicting");
    })
    .openapi(acceptRoute, async (c) => {
      const viewerId = c.get("user").id;
      const { id } = c.req.valid("param");
      const fromId = await db.transaction().execute(async (trx) => {
        const request = await trx
          .updateTable("friend_requests")
          .set({ status: "accepted", resolved_at: new Date() })
          .where("id", "=", id)
          .where("to_id", "=", viewerId)
          .where("status", "=", "pending")
          .returning("from_id")
          .executeTakeFirst();
        if (!request) return undefined;
        await trx
          .insertInto("friendships")
          .values(friendshipPair(viewerId, request.from_id))
          .onConflict((oc) => oc.doNothing())
          .execute();
        return request.from_id;
      });
      if (!fromId) return c.json({ error: "request_not_found" as const }, 404);

      const friend = await db
        .selectFrom("profiles")
        .select([...profileCardColumns, "profiles.pronouns"])
        .where("profiles.user_id", "=", fromId)
        .executeTakeFirstOrThrow();
      return c.json(
        { friend: { ...toUserCard(toProfileCard(friend)), pronouns: friend.pronouns } },
        200,
      );
    })
    .openapi(declineRoute, async (c) => {
      const declined = await db
        .updateTable("friend_requests")
        .set({ status: "declined", resolved_at: new Date() })
        .where("id", "=", c.req.valid("param").id)
        .where("to_id", "=", c.get("user").id)
        .where("status", "=", "pending")
        .returning("id")
        .executeTakeFirst();
      if (!declined) return c.json({ error: "request_not_found" as const }, 404);
      return c.body(null, 204);
    })
    .openapi(cancelRoute, async (c) => {
      const cancelled = await db
        .updateTable("friend_requests")
        .set({ status: "cancelled", resolved_at: new Date() })
        .where("id", "=", c.req.valid("param").id)
        .where("from_id", "=", c.get("user").id)
        .where("status", "in", ["pending", "declined"])
        .returning("id")
        .executeTakeFirst();
      if (!cancelled) return c.json({ error: "request_not_found" as const }, 404);
      return c.body(null, 204);
    });
}
