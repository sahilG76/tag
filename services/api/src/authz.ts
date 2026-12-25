import {
  type Expression,
  type ExpressionBuilder,
  expressionBuilder,
  type SqlBool,
  sql,
} from "kysely";
import type { Database, Db } from "./db.js";

/** How a viewer stands to another user: the same person, a friend, or neither. */
export type Relation = "self" | "friend" | "none";

/** What anyone signed in may see of another user's profile (Tech Spec §5.4): never boards. */
export interface ProfileCard {
  userId: string;
  username: string;
  name: string;
  photoKey: string | null;
}

/** The `profiles` columns {@link toProfileCard} reads. */
export const profileCardColumns = [
  "profiles.user_id",
  "profiles.username",
  "profiles.name",
  "profiles.photo_key",
] as const;

/**
 * Shapes a `profiles` row as a {@link ProfileCard}, dropping everything else it carries.
 *
 * @param row - A row with {@link profileCardColumns}.
 * @returns The card.
 */
export function toProfileCard(row: {
  user_id: string;
  username: string;
  name: string;
  photo_key: string | null;
}): ProfileCard {
  return { userId: row.user_id, username: row.username, name: row.name, photoKey: row.photo_key };
}

/**
 * A condition that holds when `userId` is the viewer's friend. Friendships are mutual and stored
 * once per pair, so both column orders are checked.
 *
 * @param viewerId - The signed-in user.
 * @param userId - The other user, usually a column such as `boards.owner_id`.
 * @returns An `exists` condition over `friendships`.
 */
export function isFriendOf(viewerId: string, userId: Expression<string>) {
  const eb = expressionBuilder<Database, "friendships">();
  return eb.exists(
    eb
      .selectFrom("friendships")
      .select(eb.lit(1).as("one"))
      .where((f) =>
        f.or([
          f.and([f("friendships.user_a", "=", viewerId), f("friendships.user_b", "=", userId)]),
          f.and([f("friendships.user_b", "=", viewerId), f("friendships.user_a", "=", userId)]),
        ]),
      ),
  );
}

/**
 * The board visibility rule (Tech Spec §5.4): the owner sees every board they own; a friend of the
 * owner also sees the owner's friends-visible boards; nobody else sees any. Checked inside each
 * query, so an unfriend takes effect on the next read.
 *
 * @param viewerId - The signed-in user.
 * @returns A `where` condition for queries over `boards`.
 */
export function boardVisibleTo(viewerId: string) {
  return (eb: ExpressionBuilder<Database, "boards">): Expression<SqlBool> =>
    eb.or([
      eb("boards.owner_id", "=", viewerId),
      eb.and([
        eb("boards.visibility", "=", "friends"),
        isFriendOf(viewerId, eb.ref("boards.owner_id")),
      ]),
    ]);
}

/**
 * The boards a viewer may see, as a query to narrow further and select from.
 *
 * @example Someone's profile boards: `visibleBoards(db, viewerId).where("boards.owner_id", "=", userId)`
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @returns A select query over `boards`, filtered by {@link boardVisibleTo}.
 */
export function visibleBoards(db: Db, viewerId: string) {
  return db.selectFrom("boards").where(boardVisibleTo(viewerId));
}

/**
 * The ids of the viewer's friends, as a query to select from or test membership in. Reads the
 * viewer's friendships by index, so it suits queries that start from every friend at once.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @returns A select query with one `id` per friend.
 */
export function friendIds(db: Db, viewerId: string) {
  return db
    .selectFrom("friendships")
    .select("friendships.user_b as id")
    .where("friendships.user_a", "=", viewerId)
    .unionAll(
      db
        .selectFrom("friendships")
        .select("friendships.user_a as id")
        .where("friendships.user_b", "=", viewerId),
    );
}

/**
 * Every friends-visible board of every friend of the viewer, for the Friends feed. The same rule
 * as {@link boardVisibleTo} without the viewer's own boards.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @returns A select query over `boards`.
 */
export function friendsBoards(db: Db, viewerId: string) {
  return db
    .selectFrom("boards")
    .where("boards.visibility", "=", "friends")
    .where("boards.owner_id", "in", friendIds(db, viewerId));
}

/**
 * The items of one board, only when the viewer may see the board and only Tags of the board's
 * owner, as a query over `board_items` alone to select from and page. The board check and the items
 * read are one query, so a page fetched after an unfriend comes back empty.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @param boardId - The board.
 * @returns A select query over `board_items`.
 */
export function visibleBoardItems(db: Db, viewerId: string, boardId: string) {
  return db
    .selectFrom("board_items")
    .where("board_items.board_id", "=", boardId)
    .where((eb) =>
      eb.exists(
        eb
          .selectFrom("boards")
          .select(eb.lit(1).as("one"))
          .whereRef("boards.id", "=", "board_items.board_id")
          .where(boardVisibleTo(viewerId))
          .where((inner) =>
            inner.exists(
              inner
                .selectFrom("tags")
                .select(inner.lit(1).as("one"))
                .whereRef("tags.id", "=", "board_items.tag_id")
                .whereRef("tags.user_id", "=", "boards.owner_id"),
            ),
          ),
      ),
    );
}

/**
 * The viewer's own Tags list (Tech Spec §5.4: owner only), as a query to narrow and select from.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @returns A select query over `tags` limited to the viewer's.
 */
export function ownTags(db: Db, viewerId: string) {
  return db.selectFrom("tags").where("tags.user_id", "=", viewerId);
}

/**
 * How the viewer stands to another user.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @param userId - The other user.
 * @returns `self`, `friend` or `none`.
 */
export async function relationTo(db: Db, viewerId: string, userId: string): Promise<Relation> {
  if (viewerId === userId) return "self";
  const row = await db
    .selectNoFrom(isFriendOf(viewerId, sql.val(userId)).as("friend"))
    .executeTakeFirstOrThrow();
  return row.friend ? "friend" : "none";
}

/**
 * Finds a profile by username with the fields anyone signed in may see (Tech Spec §5.4), and how
 * the viewer stands to its owner. Boards come only from {@link visibleBoards}, which gives a
 * non-friend none.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @param username - A normalized username.
 * @returns The card and relation, or undefined when no profile has that username.
 */
export async function findProfileCard(
  db: Db,
  viewerId: string,
  username: string,
): Promise<{ card: ProfileCard; relation: Relation } | undefined> {
  const row = await db
    .selectFrom("profiles")
    .select((eb) => [
      ...profileCardColumns,
      isFriendOf(viewerId, eb.ref("profiles.user_id")).as("friend"),
    ])
    .where("profiles.username", "=", username)
    .executeTakeFirst();
  if (!row) return undefined;
  const relation: Relation = row.user_id === viewerId ? "self" : row.friend ? "friend" : "none";
  return { card: toProfileCard(row), relation };
}
