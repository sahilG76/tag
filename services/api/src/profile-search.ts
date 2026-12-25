import { type Expression, sql } from "kysely";
import { ownTags, visibleBoards } from "./authz.js";
import type { Db } from "./db.js";
import { queryWords } from "./search.js";
import { foldedName, foldName } from "./spelling.js";

/** Most Tags, and most boards, one profile search finds. */
export const PROFILE_SEARCH_LIMIT = 100;

/** What a profile search found. */
export interface ProfileMatches {
  /** The matching Tags' ids, newest first. */
  tagIds: string[];
  /** The matching boards' ids, most recently changed first. */
  boardIds: string[];
}

function contains(text: Expression<string | null>, word: string) {
  const folded = foldName(word);
  if (folded === "") return sql<boolean>`strpos(lower(${text}), ${word}) > 0`;
  return sql<boolean>`exists (
    select 1 from regexp_split_to_table(${text}, '\\s+') as part(word)
    where strpos(${foldedName(sql.ref("part.word"))}, ${folded}) > 0
  )`;
}

/**
 * Finds the viewer's boards by name and Tags by title and brand (Tech Spec §5.6). Every word of the
 * query must appear somewhere in the name, or in the title or brand, whatever its case, accents or
 * punctuation.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @param q - The query as typed.
 * @returns At most {@link PROFILE_SEARCH_LIMIT} of each.
 */
export async function findInProfile(db: Db, viewerId: string, q: string): Promise<ProfileMatches> {
  const words = queryWords(q);
  if (words.length === 0) return { tagIds: [], boardIds: [] };
  const [tags, boards] = await Promise.all([
    ownTags(db, viewerId)
      .innerJoin("products", "products.id", "tags.product_id")
      .select("tags.id")
      .where((eb) =>
        eb.and(
          words.map((word) =>
            eb.or([
              contains(eb.ref("products.title"), word),
              contains(eb.ref("products.brand"), word),
            ]),
          ),
        ),
      )
      .orderBy("tags.id", "desc")
      .limit(PROFILE_SEARCH_LIMIT)
      .execute(),
    visibleBoards(db, viewerId)
      .select("boards.id")
      .where("boards.owner_id", "=", viewerId)
      .where((eb) => eb.and(words.map((word) => contains(eb.ref("boards.name"), word))))
      .orderBy("boards.updated_at", "desc")
      .orderBy("boards.id", "desc")
      .limit(PROFILE_SEARCH_LIMIT)
      .execute(),
  ]);
  return { tagIds: tags.map((row) => row.id), boardIds: boards.map((row) => row.id) };
}
