import { randomUUID } from "node:crypto";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import {
  findProfileCard,
  ownTags,
  relationTo,
  visibleBoardItems,
  visibleBoards,
} from "../src/authz.js";
import { testDb } from "./db.js";

const db = testDb();
const sourceId = randomUUID();
const productIds = [randomUUID(), randomUUID(), randomUUID()];
const userIds: string[] = [];

async function createUser(name: string) {
  const id = randomUUID();
  userIds.push(id);
  const username = `authz${id.replace(/-/g, "").slice(0, 12)}`;
  await db
    .insertInto("user")
    .values({ id, name, email: `${id}@authz.test`, emailVerified: true })
    .execute();
  await db
    .insertInto("profiles")
    .values({ user_id: id, username, name, pronouns: "they/them", photo_key: `u/${id}/p` })
    .execute();
  return { id, username };
}

async function befriend(a: string, b: string) {
  const [user_a, user_b] = [a, b].sort() as [string, string];
  await db.insertInto("friendships").values({ user_a, user_b }).execute();
}

async function unfriend(a: string, b: string) {
  const [user_a, user_b] = [a, b].sort() as [string, string];
  await db
    .deleteFrom("friendships")
    .where("user_a", "=", user_a)
    .where("user_b", "=", user_b)
    .execute();
}

async function createBoard(ownerId: string, visibility: "private" | "friends", tagIds: string[]) {
  const board = await db
    .insertInto("boards")
    .values({ owner_id: ownerId, name: `${visibility} board`, visibility, position: "a0" })
    .returning("id")
    .executeTakeFirstOrThrow();
  if (tagIds.length > 0) {
    await db
      .insertInto("board_items")
      .values(tagIds.map((tag_id, i) => ({ board_id: board.id, tag_id, position: `a${i}` })))
      .execute();
  }
  return board.id;
}

const boardIdsSeenBy = async (viewerId: string, ownerId: string) =>
  (
    await visibleBoards(db, viewerId)
      .select("boards.id")
      .where("boards.owner_id", "=", ownerId)
      .orderBy("boards.id")
      .execute()
  ).map((row) => row.id);

const itemTagIdsSeenBy = async (viewerId: string, boardId: string) =>
  (
    await visibleBoardItems(db, viewerId, boardId)
      .select("board_items.tag_id")
      .orderBy("board_items.position")
      .execute()
  ).map((row) => row.tag_id);

let owner: { id: string; username: string };
let friend: { id: string; username: string };
let stranger: { id: string; username: string };
let ownerTagIds: string[];
let friendTagId: string;
let privateBoardId: string;
let friendsBoardId: string;

beforeAll(async () => {
  await db
    .insertInto("sources")
    .values({ id: sourceId, kind: "shopify", name: "Authz Test", domain: `${sourceId}.example` })
    .execute();
  await db
    .insertInto("products")
    .values(
      productIds.map((id, i) => ({
        id,
        source_id: sourceId,
        external_id: `authz-${i}`,
        title: `Product ${i}`,
        store_name: "Authz Test",
        url: `https://authz.example/products/${i}`,
        currency: "USD",
      })),
    )
    .execute();

  owner = await createUser("Owner");
  friend = await createUser("Friend");
  stranger = await createUser("Stranger");
  await befriend(owner.id, friend.id);

  ownerTagIds = (
    await db
      .insertInto("tags")
      .values(
        productIds.map((product_id) => ({ user_id: owner.id, product_id, source: "explore" })),
      )
      .returning("id")
      .execute()
  ).map((row) => row.id);
  friendTagId = (
    await db
      .insertInto("tags")
      .values({ user_id: friend.id, product_id: productIds[0] ?? "", source: "explore" })
      .returning("id")
      .executeTakeFirstOrThrow()
  ).id;

  privateBoardId = await createBoard(owner.id, "private", [ownerTagIds[0] ?? ""]);
  friendsBoardId = await createBoard(owner.id, "friends", ownerTagIds.slice(1));
});

afterAll(async () => {
  await db.deleteFrom("user").where("id", "in", userIds).execute();
  await db.deleteFrom("products").where("source_id", "=", sourceId).execute();
  await db.deleteFrom("sources").where("id", "=", sourceId).execute();
  await db.destroy();
});

describe("Tags list", () => {
  it("shows the owner every one of their Tags", async () => {
    const ids = (await ownTags(db, owner.id).select("tags.id").execute()).map((row) => row.id);
    expect(ids.sort()).toEqual([...ownerTagIds].sort());
  });

  it("never shows a friend's Tags, even ones on a friends-visible board", async () => {
    const ids = (await ownTags(db, friend.id).select("tags.id").execute()).map((row) => row.id);
    expect(ids).toEqual([friendTagId]);
  });
});

describe("private boards", () => {
  it("are visible to the owner, with their items", async () => {
    expect(await boardIdsSeenBy(owner.id, owner.id)).toContain(privateBoardId);
    expect(await itemTagIdsSeenBy(owner.id, privateBoardId)).toEqual([ownerTagIds[0]]);
  });

  it("are hidden from a friend", async () => {
    expect(await boardIdsSeenBy(friend.id, owner.id)).not.toContain(privateBoardId);
    expect(await itemTagIdsSeenBy(friend.id, privateBoardId)).toEqual([]);
  });

  it("are hidden from a non-friend", async () => {
    expect(await itemTagIdsSeenBy(stranger.id, privateBoardId)).toEqual([]);
  });
});

describe("friends-visible boards", () => {
  it("are visible to the owner", async () => {
    expect(await boardIdsSeenBy(owner.id, owner.id)).toEqual(
      [privateBoardId, friendsBoardId].sort(),
    );
    expect(await itemTagIdsSeenBy(owner.id, friendsBoardId)).toEqual(ownerTagIds.slice(1));
  });

  it("are visible to a friend, whichever side of the stored pair they are", async () => {
    const other = await createUser("Other");
    const otherBoardId = await createBoard(other.id, "friends", []);
    await befriend(other.id, friend.id);
    await befriend(other.id, stranger.id);

    expect(await boardIdsSeenBy(friend.id, owner.id)).toEqual([friendsBoardId]);
    expect(await itemTagIdsSeenBy(friend.id, friendsBoardId)).toEqual(ownerTagIds.slice(1));
    expect(await boardIdsSeenBy(friend.id, other.id)).toEqual([otherBoardId]);
    expect(await boardIdsSeenBy(stranger.id, other.id)).toEqual([otherBoardId]);
  });

  it("are hidden from a non-friend", async () => {
    expect(await boardIdsSeenBy(stranger.id, owner.id)).toEqual([]);
    expect(await itemTagIdsSeenBy(stranger.id, friendsBoardId)).toEqual([]);
  });

  it("stop showing to a friend at once when the owner unfriends them while the board is open", async () => {
    const viewer = await createUser("Viewer");
    await befriend(owner.id, viewer.id);

    const firstPage = await visibleBoardItems(db, viewer.id, friendsBoardId)
      .select("board_items.tag_id")
      .orderBy("board_items.position")
      .limit(1)
      .execute();
    expect(firstPage.map((row) => row.tag_id)).toEqual([ownerTagIds[1]]);

    await unfriend(owner.id, viewer.id);

    const nextPage = await visibleBoardItems(db, viewer.id, friendsBoardId)
      .select("board_items.tag_id")
      .orderBy("board_items.position")
      .offset(1)
      .execute();
    expect(nextPage).toEqual([]);
    expect(await boardIdsSeenBy(viewer.id, owner.id)).toEqual([]);
    expect(await itemTagIdsSeenBy(owner.id, friendsBoardId)).toEqual(ownerTagIds.slice(1));
  });
});

describe("board items", () => {
  it("are board_items rows only, so selectAll and position order work", async () => {
    const rows = await visibleBoardItems(db, friend.id, friendsBoardId)
      .selectAll()
      .orderBy("position")
      .execute();
    expect(rows.map((row) => [row.tag_id, row.position])).toEqual([
      [ownerTagIds[1], "a0"],
      [ownerTagIds[2], "a1"],
    ]);
    expect(Object.keys(rows[0] ?? {}).sort()).toEqual([
      "added_at",
      "board_id",
      "position",
      "tag_id",
    ]);
  });

  it("leave out a Tag that belongs to someone other than the board's owner", async () => {
    const boardId = await createBoard(owner.id, "friends", [ownerTagIds[1] ?? "", friendTagId]);

    expect(await itemTagIdsSeenBy(friend.id, boardId)).toEqual([ownerTagIds[1]]);
    expect(await itemTagIdsSeenBy(owner.id, boardId)).toEqual([ownerTagIds[1]]);
    await db.deleteFrom("boards").where("id", "=", boardId).execute();
  });
});

describe("profiles", () => {
  it("give a non-friend only name, username and photo, and no boards", async () => {
    const found = await findProfileCard(db, stranger.id, owner.username);
    expect(found).toEqual({
      relation: "none",
      card: {
        userId: owner.id,
        username: owner.username,
        name: "Owner",
        photoKey: `u/${owner.id}/p`,
      },
    });
    expect(await boardIdsSeenBy(stranger.id, owner.id)).toEqual([]);
  });

  it("mark a friend as a friend, who sees only friends-visible boards", async () => {
    const found = await findProfileCard(db, friend.id, owner.username);
    expect(found?.relation).toBe("friend");
    expect(Object.keys(found?.card ?? {}).sort()).toEqual([
      "name",
      "photoKey",
      "userId",
      "username",
    ]);
    expect(await boardIdsSeenBy(friend.id, owner.id)).toEqual([friendsBoardId]);
  });

  it("mark your own profile as self", async () => {
    expect((await findProfileCard(db, owner.id, owner.username))?.relation).toBe("self");
  });

  it("answer undefined for an unknown username", async () => {
    expect(await findProfileCard(db, owner.id, "nobody.here.xyz")).toBeUndefined();
  });
});

describe("relationTo", () => {
  it("tells self, friend and none apart, in both directions", async () => {
    expect(await relationTo(db, owner.id, owner.id)).toBe("self");
    expect(await relationTo(db, owner.id, friend.id)).toBe("friend");
    expect(await relationTo(db, friend.id, owner.id)).toBe("friend");
    expect(await relationTo(db, owner.id, stranger.id)).toBe("none");
  });
});
