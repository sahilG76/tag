import { generateNKeysBetween } from "fractional-indexing";
import { type Expression, type Kysely, sql } from "kysely";
import type { Database, Db } from "./db.js";

/** Most Tags one board holds (Q10). */
export const BOARD_TAG_LIMIT = 200;

/** Thrown inside a transaction when adding Tags would take a board past {@link BOARD_TAG_LIMIT}. */
export class BoardFullError extends Error {
  constructor(readonly boardId: string) {
    super(`board ${boardId} would hold more than ${BOARD_TAG_LIMIT} Tags`);
  }
}

/**
 * A fractional-index `position` column compared byte by byte, the order the keys are generated
 * in, whatever the database's collation.
 *
 * @param column - A `position` column, such as `board_items.position`.
 * @returns The column under the `C` collation, for `orderBy` and comparisons.
 */
export function byteOrder(column: string): Expression<string> {
  return sql<string>`${sql.ref(column)} collate "C"`;
}

/**
 * Locks the given boards of one owner for the rest of the transaction, so concurrent writes to
 * the same board count its Tags one at a time.
 *
 * @param trx - The open transaction.
 * @param ownerId - The signed-in user.
 * @param boardIds - Boards to lock.
 * @returns The ids among them that exist and belong to the owner.
 */
export async function lockOwnBoards(
  trx: Kysely<Database>,
  ownerId: string,
  boardIds: string[],
): Promise<string[]> {
  if (boardIds.length === 0) return [];
  const rows = await trx
    .selectFrom("boards")
    .select("id")
    .where("owner_id", "=", ownerId)
    .where("id", "in", boardIds)
    .orderBy("id")
    .forUpdate()
    .execute();
  return rows.map((row) => row.id);
}

/** Returned from a {@link retryOnMove} attempt when the Tag joined a board it hadn't locked. */
export const RETRY = Symbol("retry");

const MAX_ATTEMPTS = 5;

/**
 * Runs a transaction again, from the start, while it answers {@link RETRY}.
 *
 * @param db - The database.
 * @param work - The transaction body.
 * @returns What the last attempt returned.
 * @throws Error when every attempt asked to retry.
 */
export async function retryOnMove<T>(
  db: Db,
  work: (trx: Kysely<Database>) => Promise<T | typeof RETRY>,
): Promise<T> {
  for (let attempt = 0; attempt < MAX_ATTEMPTS; attempt++) {
    const result = await db.transaction().execute(work);
    if (result !== RETRY) return result as T;
  }
  throw new Error(`gave up after ${MAX_ATTEMPTS} attempts: the Tag kept joining boards`);
}

/**
 * Locks one of the owner's Tags together with every board it is on and any other given boards,
 * always boards first and the Tag second, the order every Tag and board write takes.
 *
 * `update` mode locks the Tag against new board items (they take `KEY SHARE` on it), for
 * deleting it. `no key update` mode lets board items keep being added while the Tag's boards are
 * changed.
 *
 * @param trx - The open transaction.
 * @param ownerId - The signed-in user.
 * @param tagId - The Tag.
 * @param boardIds - Other boards to lock, such as the ones the Tag is moving to.
 * @param mode - The Tag's row lock.
 * @returns The boards the Tag is on and the boards locked, `not_found` when the owner has no such Tag, or {@link RETRY} when the Tag joined a board after the boards were locked.
 */
export async function lockTagAndBoards(
  trx: Kysely<Database>,
  ownerId: string,
  tagId: string,
  boardIds: string[],
  mode: "update" | "no key update",
): Promise<{ current: string[]; locked: string[] } | "not_found" | typeof RETRY> {
  const holding = async () =>
    (
      await trx.selectFrom("board_items").select("board_id").where("tag_id", "=", tagId).execute()
    ).map((item) => item.board_id);

  const locked = await lockOwnBoards(trx, ownerId, [
    ...new Set([...boardIds, ...(await holding())]),
  ]);
  const tag = await trx
    .selectFrom("tags")
    .select("id")
    .where("id", "=", tagId)
    .where("user_id", "=", ownerId)
    .$call((qb) => (mode === "update" ? qb.forUpdate() : qb.forNoKeyUpdate()))
    .executeTakeFirst();
  if (!tag) return "not_found";
  const current = await holding();
  if (current.some((boardId) => !locked.includes(boardId))) return RETRY;
  return { current, locked };
}

async function friendsVisibleSince(
  trx: Kysely<Database>,
  tagIds: string[],
): Promise<Map<string, string>> {
  if (tagIds.length === 0) return new Map();
  const rows = await trx
    .selectFrom("board_items")
    .innerJoin("boards", "boards.id", "board_items.board_id")
    .distinctOn("board_items.tag_id")
    .select(["board_items.tag_id", sql<string>`board_items.added_at::text`.as("added_at")])
    .where("board_items.tag_id", "in", tagIds)
    .where("boards.visibility", "=", "friends")
    .orderBy("board_items.tag_id")
    .orderBy(sql`greatest(board_items.added_at, boards.shared_at)`)
    .orderBy("boards.id")
    .execute();
  return new Map(rows.map((row) => [row.tag_id, row.added_at]));
}

/**
 * Appends Tags to the end of locked boards in the given order, skipping Tags a board already
 * holds, and moves each changed board's `updated_at`. A friends-visible board that gets its first
 * Tag is marked shared (Q5).
 *
 * A Tag that is already on a friends-visible board keeps that `added_at` on another one, so the
 * Friends feed doesn't show it as new. When moving a Tag, append it before removing it from the
 * boards it leaves.
 *
 * @param trx - The open transaction, with the boards locked by {@link lockOwnBoards}.
 * @param boardIds - Boards owned by the Tags' owner.
 * @param tagIds - Tags owned by the boards' owner.
 * @returns How many Tags were added across the boards.
 * @throws BoardFullError when a board would hold more than {@link BOARD_TAG_LIMIT} Tags.
 */
export async function appendToBoards(
  trx: Kysely<Database>,
  boardIds: string[],
  tagIds: string[],
): Promise<number> {
  if (boardIds.length === 0) return 0;
  const visibleSince = await friendsVisibleSince(trx, tagIds);
  const friendsVisible = await trx
    .selectFrom("boards")
    .select("id")
    .where("id", "in", boardIds)
    .where("visibility", "=", "friends")
    .execute();
  const friendsVisibleIds = new Set(friendsVisible.map((board) => board.id));
  let added = 0;
  for (const boardId of boardIds) {
    const present = await trx
      .selectFrom("board_items")
      .select(["tag_id", "position"])
      .where("board_id", "=", boardId)
      .execute();
    const held = new Set(present.map((item) => item.tag_id));
    const fresh = [...new Set(tagIds)].filter((tagId) => !held.has(tagId));
    if (fresh.length === 0) continue;
    if (present.length + fresh.length > BOARD_TAG_LIMIT) throw new BoardFullError(boardId);

    const last = present.reduce<string | null>(
      (max, item) => (max === null || item.position > max ? item.position : max),
      null,
    );
    const keys = generateNKeysBetween(last, null, fresh.length);
    await trx
      .insertInto("board_items")
      .values(
        fresh.map((tag_id, i) => {
          const since = friendsVisibleIds.has(boardId) ? visibleSince.get(tag_id) : undefined;
          return {
            board_id: boardId,
            tag_id,
            position: keys[i] as string,
            added_at: since ? sql`${since}::timestamptz` : sql`now()`,
          };
        }),
      )
      .execute();
    await trx
      .updateTable("boards")
      .set((eb) => ({
        updated_at: sql`now()`,
        shared_at: eb
          .case()
          .when("visibility", "=", "friends")
          .then(eb.fn.coalesce("shared_at", sql<Date>`now()`))
          .else(eb.ref("shared_at"))
          .end(),
      }))
      .where("id", "=", boardId)
      .execute();
    added += fresh.length;
  }
  return added;
}

/**
 * Moves `updated_at` on boards whose Tags changed, for the Recent sort (Q14).
 *
 * @param trx - The open transaction.
 * @param boardIds - The changed boards.
 */
export async function touchBoards(trx: Kysely<Database>, boardIds: string[]): Promise<void> {
  if (boardIds.length === 0) return;
  await trx
    .updateTable("boards")
    .set({ updated_at: sql`now()` })
    .where("id", "in", boardIds)
    .execute();
}
