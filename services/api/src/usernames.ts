import { randomInt } from "node:crypto";
import type { Db } from "./db.js";

/** The username rule (Tech Spec §3, Q13): 3–20 characters from `a–z 0–9 . _`. */
export const USERNAME_PATTERN = /^[a-z0-9._]{3,20}$/;

/** The shortest and longest usernames allowed. */
export const USERNAME_MIN = 3;
export const USERNAME_MAX = 20;

/**
 * Trims and lowercases what someone typed. Usernames are case-insensitive, so `Alex` and `alex` are
 * the same name.
 *
 * @param input - The typed username, with or without a leading `@`.
 * @returns The username to check against {@link USERNAME_PATTERN}.
 */
export function normalizeUsername(input: string): string {
  return input.trim().replace(/^@/, "").toLowerCase();
}

/**
 * Whether a normalized username follows the rule.
 *
 * @param username - A username from {@link normalizeUsername}.
 * @returns True when it is 3–20 characters of `a–z 0–9 . _`.
 */
export function isValidUsername(username: string): boolean {
  return USERNAME_PATTERN.test(username);
}

const RESERVED_USERNAMES = new Set(["search"]);

/**
 * Whether nobody may take a username because its profile couldn't be opened: `/v1/users/<name>`
 * is another route.
 *
 * @param username - A username from {@link normalizeUsername}.
 * @returns True when the username is reserved. Answer as if someone has it.
 */
export function isReservedUsername(username: string): boolean {
  return RESERVED_USERNAMES.has(username);
}

function base(text: string): string {
  return text
    .normalize("NFKD")
    .toLowerCase()
    .replace(/\s+/g, ".")
    .replace(/[^a-z0-9._]/g, "")
    .replace(/[._]{2,}/g, ".")
    .replace(/^[._]+|[._]+$/g, "")
    .slice(0, USERNAME_MAX);
}

/**
 * Builds candidate usernames from what someone typed and their name, valid ones only, most
 * natural first. Candidates with numbers end in random digits, so two people asking at once get
 * different ones.
 *
 * @param requested - The username that was asked for.
 * @param name - The person's name, used when the request has too little to build on.
 * @returns Distinct valid candidates, not including `requested`.
 */
export function usernameCandidates(requested: string, name: string): string[] {
  const roots = [base(requested), base(name), base(name).replace(/\./g, "")]
    .map((root) => (root.length >= USERNAME_MIN ? root : ""))
    .filter(Boolean);
  if (roots.length === 0) roots.push("tagger");

  const candidates: string[] = [];
  for (const root of new Set(roots)) {
    const short = root.slice(0, USERNAME_MAX - 4);
    candidates.push(
      root,
      `${short}.${randomInt(10, 100)}`,
      `${short}_${randomInt(10, 100)}`,
      `${short}${randomInt(100, 1000)}`,
      `${short}${randomInt(1000, 10000)}`,
    );
  }
  return [...new Set(candidates)].filter(
    (candidate) =>
      candidate !== requested && isValidUsername(candidate) && !isReservedUsername(candidate),
  );
}

/**
 * Suggests usernames nobody has taken.
 *
 * @param db - The database.
 * @param requested - The username that was asked for.
 * @param name - The person's name.
 * @param count - How many to return.
 * @returns Up to `count` free usernames.
 */
export async function suggestUsernames(
  db: Db,
  requested: string,
  name: string,
  count = 3,
): Promise<string[]> {
  const candidates = usernameCandidates(requested, name);
  if (candidates.length === 0) return [];
  const taken = await db
    .selectFrom("profiles")
    .select("username")
    .where("username", "in", candidates)
    .execute();
  const takenSet = new Set(taken.map((row) => row.username.toLowerCase()));
  return candidates.filter((candidate) => !takenSet.has(candidate)).slice(0, count);
}
