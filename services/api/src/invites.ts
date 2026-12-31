import { randomInt } from "node:crypto";
import type { Db } from "./db.js";
import { findableProfile } from "./friends.js";

const CODE_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
const CODE_LENGTH = 22;

/**
 * Makes an invite code: 22 random letters and digits, about 131 bits, so codes can't be guessed.
 * Letters and digits only, because messaging apps cut other characters off the end of a link.
 *
 * @returns A new code from a cryptographically secure source.
 */
export function newInviteCode(): string {
  return Array.from({ length: CODE_LENGTH }, () =>
    CODE_ALPHABET.charAt(randomInt(CODE_ALPHABET.length)),
  ).join("");
}

/**
 * A person's invite code, made the first time they ask and the same from then on.
 *
 * @param db - The database.
 * @param userId - The inviter.
 * @returns Their code.
 */
export async function inviteCodeOf(db: Db, userId: string): Promise<string> {
  await db
    .insertInto("invites")
    .values({ user_id: userId, code: newInviteCode() })
    .onConflict((oc) => oc.column("user_id").doNothing())
    .execute();
  const { code } = await db
    .selectFrom("invites")
    .select("code")
    .where("user_id", "=", userId)
    .executeTakeFirstOrThrow();
  return code;
}

/**
 * The profile behind an invite code, as a query to select from. Empty for an unknown code, and for
 * a deleted account, whose code is deleted with it.
 *
 * @param db - The database.
 * @param code - The code from the invite link.
 * @returns A select query over `profiles` with at most one row.
 */
export function inviterProfile(db: Db, code: string) {
  return db
    .selectFrom("profiles")
    .where(findableProfile())
    .where("profiles.user_id", "in", (eb) =>
      eb.selectFrom("invites").select("invites.user_id").where("invites.code", "=", code),
    );
}
