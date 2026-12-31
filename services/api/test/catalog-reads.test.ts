import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";

const sourceDir = fileURLToPath(new URL("../src", import.meta.url));

const TABLES = "(?:products|product_images|sources)";
const RAW_SQL = new RegExp(
  `\\b(?:from|join|update|into|table|using)\\s+(?:only\\s+)?(?:public\\.)?"?${TABLES}\\b`,
  "i",
);
const COMMA_JOIN = new RegExp(
  `\\bfrom\\s+[^;()]*,\\s*(?:lateral\\s+)?(?:public\\.)?"?${TABLES}\\b(?!\\.)`,
  "i",
);
const BUILDER = new RegExp(
  `(?:selectFrom|[jJ]oin|insertInto|updateTable|deleteFrom|mergeInto|using|from|table)\\(\\s*\\[?\\s*["'\`](?:public\\.)?${TABLES}\\b`,
);

function withoutComments(code: string) {
  return code.replace(/\/\*[\s\S]*?\*\//g, "").replace(/^\s*\/\/.*$/gm, "");
}

function withoutDescriptions(code: string) {
  return code.replace(/\b(?:description|summary):\s*(?:"[^"\n]*"|'[^'\n]*'|`[^`]*`)/g, "");
}

function readsProductTables(code: string) {
  const checked = withoutDescriptions(withoutComments(code));
  return [RAW_SQL, COMMA_JOIN, BUILDER].some((pattern) => pattern.test(checked));
}

describe("product reads", () => {
  const files = readdirSync(sourceDir, { recursive: true, encoding: "utf8" }).filter((file) =>
    file.endsWith(".ts"),
  );

  it("finds the API's source", () => {
    expect(files).toContain("explore.ts");
  });

  it.each(files)("%s reads products only through the views that apply hidden brands", (file) => {
    expect(readsProductTables(readFileSync(join(sourceDir, file), "utf8"))).toBe(false);
  });

  it.each([
    "sql`select id from products where listed`",
    "sql`select id from tags join products on true`",
    'sql`select id from public."products"`',
    "sql`select 1 from tags, products where true`",
    "sql`select key\n  from\n  product_images`",
    "sql`select domain from sources`",
    'db.selectFrom("products").selectAll()',
    'db.selectFrom("products as p").selectAll()',
    'db.selectFrom(["tags", "boards"]).innerJoin("product_images", "a", "b")',
    'db.selectFrom("tags").leftJoin(\n  "products",\n  "a", "b")',
  ])("catches a read that skips them: %s", (code) => {
    expect(readsProductTables(code)).toBe(true);
  });

  it.each([
    "sql`select id from catalog_products as products where products.listed`",
    'db.selectFrom("catalog_products as products").select("products.id")',
    'db.selectFrom("catalog_product_images as product_images").select("key")',
    'defineRoute({ description: "The database to read, from products to boards." })',
  ])("allows a read through them: %s", (code) => {
    expect(readsProductTables(code)).toBe(false);
  });
});
