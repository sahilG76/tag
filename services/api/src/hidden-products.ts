import { type Kysely, sql } from "kysely";
import type { Database, Db } from "./db.js";
import { rankingConfig } from "./ranking-config.js";
import { brandDimId, decay, decayedScore, lockTaste } from "./taste.js";

const weights = rankingConfig.taste.suggestLess;

/** What came of "Suggest less like this". */
export type HideResult = "hidden" | "unknown_product" | { taggedAs: string };

/**
 * Hides a product from a person's Explore and lowers their taste for its styles and brand, and less
 * so its category. Hiding it again changes nothing. A product they have tagged isn't hidden.
 *
 * @param db - The database.
 * @param userId - The person.
 * @param productId - The product.
 * @returns Whether it is hidden, or why not: no such product, or the Tag they have of it.
 */
export async function hideProduct(db: Db, userId: string, productId: string): Promise<HideResult> {
  return db.transaction().execute(async (trx) => {
    await lockTaste(trx, userId);
    const product = await trx
      .selectFrom("catalog_products as products")
      .leftJoin("tags", (join) =>
        join.onRef("tags.product_id", "=", "products.id").on("tags.user_id", "=", userId),
      )
      .select("tags.id as tag_id")
      .where("products.id", "=", productId)
      .executeTakeFirst();
    if (!product) return "unknown_product";
    if (product.tag_id) return { taggedAs: product.tag_id };
    await sql`
      with change as (
        select 'label' as dim, labels.id::text as dim_id,
          case labels.kind
            when 'style' then ${sql.lit(weights.style)}
            else ${sql.lit(weights.category)}
          end * product_labels.weight as score
        from product_labels
        join labels on labels.id = product_labels.label_id
        where product_labels.product_id = ${productId}
        union all
        select 'brand', ${brandDimId(sql.ref("brand"))}, ${sql.lit(weights.brand)}
        from catalog_products as products
        where id = ${productId} and ${brandDimId(sql.ref("brand"))} is not null
      ), hidden as (
        insert into hidden_products (user_id, product_id, taste)
        select ${userId}::uuid, ${productId}::uuid, coalesce(jsonb_agg(to_jsonb(change)), '[]')
        from change
        on conflict (user_id, product_id) do nothing
        returning user_id
      )
      insert into user_taste (user_id, dim, dim_id, score)
      select hidden.user_id, change.dim, change.dim_id, change.score from hidden, change
      on conflict (user_id, dim, dim_id) do update
      set score = ${decayedScore()} + excluded.score, updated_at = now()
    `.execute(trx);
    return "hidden";
  });
}

/**
 * Shows a hidden product in a person's Explore again and gives back what is left of the taste that
 * hiding it took. Does nothing when it isn't hidden.
 *
 * @param trx - The open transaction, with any board and Tag locks already taken.
 * @param userId - The person.
 * @param productId - The product.
 */
export async function unhideProduct(
  trx: Kysely<Database>,
  userId: string,
  productId: string,
): Promise<void> {
  await lockTaste(trx, userId);
  await sql`
    with shown as (
      delete from hidden_products
      where user_id = ${userId} and product_id = ${productId}
      returning taste, created_at
    ), change as (
      select entry.dim, entry.dim_id, entry.score * ${decay(sql.ref("shown.created_at"))} as score
      from shown, jsonb_to_recordset(shown.taste) as entry(dim text, dim_id text, score float8)
    )
    update user_taste
    set score = ${decayedScore()} - change.score, updated_at = now()
    from change
    where user_taste.user_id = ${userId}
      and user_taste.dim = change.dim
      and user_taste.dim_id = change.dim_id
  `.execute(trx);
}
