import { generateNKeysBetween } from "fractional-indexing";
import { type Expression, type Kysely, sql } from "kysely";
import type { Database } from "./db.js";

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

/**
 * Appends Tags to the end of locked boards in the given order, skipping Tags a board already
 * holds, and moves each changed board's `updated_at`. A friends-visible board that gets its first
 * Tag is marked shared (Q5).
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
        fresh.map((tag_id, i) => ({ board_id: boardId, tag_id, position: keys[i] as string })),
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
