import { type Expression, sql } from "kysely";
import { ownTags, visibleBoards } from "./authz.js";
import type { Db } from "./db.js";
import { queryWords } from "./search.js";
import { foldedName } from "./spelling.js";

/** Most Tags, and most boards, one profile search finds. */
export const PROFILE_SEARCH_LIMIT = 100;

/** What a profile search found. */
export interface ProfileMatches {
  /** The matching Tags' ids, newest first. */
  tagIds: string[];
  /** The matching boards' ids, most recently changed first. */
  boardIds: string[];
}

const ONLY_PUNCTUATION = /^[\p{P}\p{Sm}\p{Sc}\p{Sk}]+$/u;

function searchedWords(q: string): string[] {
  const words = queryWords(q);
  const named = words.some((word) => /[\p{L}\p{N}]/u.test(word));
  return named ? words.filter((word) => !ONLY_PUNCTUATION.test(word)) : words;
}

function spacedWords(text: Expression<string | null>) {
  const unaccented = sql`regexp_replace(lower(normalize(${text}, NFKD)), '[\\u0300-\\u036f]+', '', 'g')`;
  return sql<string>`btrim(regexp_replace(${unaccented}, '[^[:alnum:]]+', ' ', 'g'))`;
}

function contains(text: Expression<string | null>, word: string) {
  const typed = sql<string>`${word}::text`;
  return sql<boolean>`(
    strpos(lower(${text}), ${typed}) > 0
    or strpos(' ' || ${spacedWords(text)}, ' ' || nullif(${spacedWords(typed)}, '')) > 0
    or exists (
      select 1 from regexp_split_to_table(${text}, '\\s+') as part(word)
      where strpos(${foldedName(sql.ref("part.word"))}, nullif(${foldedName(typed)}, '')) > 0
    )
  )`;
}

/**
 * Finds the viewer's boards by name and Tags by title and brand (Tech Spec §5.6). Every word of the
 * query must appear somewhere in the name, or in the title or brand, whatever its case, accents or
 * punctuation: "off-white" finds "Off White" and the other way round. Words of only punctuation are
 * skipped when another has letters or digits.
 *
 * @param db - The database.
 * @param viewerId - The signed-in user.
 * @param q - The query as typed.
 * @returns At most {@link PROFILE_SEARCH_LIMIT} of each.
 */
export async function findInProfile(db: Db, viewerId: string, q: string): Promise<ProfileMatches> {
  const words = searchedWords(q);
  if (words.length === 0) return { tagIds: [], boardIds: [] };
  const [tags, boards] = await Promise.all([
    ownTags(db, viewerId)
      .innerJoin("catalog_products as products", "products.id", "tags.product_id")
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
