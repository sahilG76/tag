import { readFile } from "node:fs/promises";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { catalogTables, copyCatalog } from "../seed/catalog.js";
import { insertLabels, LabelIdConflictError } from "../seed/labels.js";
import { fixtureUserIds, seed } from "../seed/seed.js";
import { count, migratedDatabase, type ScratchDatabase } from "./databases.js";

const userTables = [
  "profiles",
  "friendships",
  "friend_requests",
  "boards",
  "tags",
  "board_items",
  "taste_picks",
];

async function fixture(name: string): Promise<string> {
  return readFile(new URL(`../seed/fixtures/${name}.sql`, import.meta.url), "utf8");
}

describe("copyCatalog", () => {
  let production: ScratchDatabase;
  let preview: ScratchDatabase;

  beforeAll(async () => {
    [production, preview] = await Promise.all([migratedDatabase(), migratedDatabase()]);
    await insertLabels(production.client);
    await production.client.query(await fixture("catalog"));
    await production.client.query("begin");
    await production.client.query(await fixture("users"));
    await production.client.query("commit");
    await production.client.query(
      `insert into label_suggestions (product_id, text) select id, 'quiet luxury' from products limit 1`,
    );
  });

  afterAll(async () => {
    await Promise.all([production?.drop(), preview?.drop()]);
  });

  it("copies every catalog table and nothing else", async () => {
    const report = await copyCatalog(production.client, preview.client, 5);

    for (const table of catalogTables) {
      expect(report[table]).toBe(await count(production.client, table));
      expect(await count(preview.client, table)).toBe(await count(production.client, table));
    }
    for (const table of [...userTables, "label_suggestions"]) {
      expect(await count(production.client, table)).toBeGreaterThan(0);
      expect(await count(preview.client, table)).toBe(0);
    }
  });

  it("copies column values exactly, arrays and tsvectors included", async () => {
    const query =
      "select id, department, label_ids, search::text, price_cents, first_seen_at from products order by id";
    expect((await preview.client.query(query)).rows).toEqual(
      (await production.client.query(query)).rows,
    );
  });

  it("keeps rows that are already there when run again", async () => {
    const report = await copyCatalog(production.client, preview.client);

    expect(Object.values(report).every((inserted) => inserted === 0)).toBe(true);
    expect(await count(preview.client, "products")).toBe(
      await count(production.client, "products"),
    );
  });
});

describe("copyCatalog with merged labels", () => {
  let production: ScratchDatabase;
  let preview: ScratchDatabase;
  const merged = "01900000-0000-7000-8000-000000000001";
  const survivor = "01900000-0000-7000-8000-00000000ffff";

  beforeAll(async () => {
    [production, preview] = await Promise.all([migratedDatabase(), migratedDatabase()]);
    await production.client.query(
      `insert into labels (id, slug, name, kind, status, merged_into) values
         ($2, 'survivor', 'Survivor', 'style', 'visible', null),
         ($1, 'merged', 'Merged', 'style', 'merged', $2)`,
      [merged, survivor],
    );
  });

  afterAll(async () => {
    await Promise.all([production?.drop(), preview?.drop()]);
  });

  it("copies a label merged into a later label in another batch", async () => {
    const report = await copyCatalog(production.client, preview.client, 1);

    expect(report.labels).toBe(2);
    const { rows } = await preview.client.query("select id, merged_into from labels order by id");
    expect(rows).toEqual([
      { id: merged, merged_into: survivor },
      { id: survivor, merged_into: null },
    ]);
  });
});

describe("seed", () => {
  let emptyProduction: ScratchDatabase;
  let preview: ScratchDatabase;

  beforeAll(async () => {
    [emptyProduction, preview] = await Promise.all([migratedDatabase(), migratedDatabase()]);
  });

  afterAll(async () => {
    await Promise.all([emptyProduction?.drop(), preview?.drop()]);
  });

  it("falls back to fixture catalog rows when production has no catalog", async () => {
    const report = await seed(preview.client, emptyProduction.client);

    expect(report.catalog).toBe("fixtures");
    expect(report.copied?.products).toBe(0);
    expect(report.counts.products).toBeGreaterThan(0);
    for (const table of ["profiles", "friendships", "boards", "tags", "board_items"]) {
      expect(report.counts[table]).toBeGreaterThan(0);
    }
  });

  it("adds every label from labels.yaml as visible, with only the designed ones in onboarding, in order", async () => {
    const kinds = await preview.client.query(
      "select kind, status, count(*)::int from labels group by kind, status order by kind",
    );
    expect(kinds.rows).toEqual([
      { kind: "category", status: "visible", count: 12 },
      { kind: "style", status: "visible", count: 43 },
    ]);
    const { rows } = await preview.client.query<{ position: number; name: string }>(
      "select o.position, l.name from onboarding_labels o join labels l on l.id = o.label_id order by o.position",
    );
    expect(rows).toHaveLength(51);
    expect(rows.slice(0, 3).map((row) => row.name)).toEqual(["Minimal", "Streetwear", "Vintage"]);
    expect(rows.slice(-8).map((row) => row.name)).toEqual([
      "Tops",
      "Bottoms",
      "Shoes",
      "Bags",
      "Jewelry",
      "Outerwear",
      "Home",
      "Beauty",
    ]);
    expect(rows.map((row) => row.position)).toEqual(
      Array.from({ length: 51 }, (_, index) => index + 1),
    );
  });

  it("labels fixture products with labels from labels.yaml", async () => {
    expect(await count(preview.client, "product_labels")).toBe(18);
  });

  it("puts every fixture Tag on a listed product and every board item on its owner's Tag", async () => {
    const { rows } = await preview.client.query<{ unlisted: number; foreign: number }>(`
      select
        (select count(*)::int from tags t join products p on p.id = t.product_id where not p.listed) as unlisted,
        (select count(*)::int from board_items i join boards b on b.id = i.board_id join tags t on t.id = i.tag_id
          where t.user_id <> b.owner_id) as foreign`);
    expect(rows[0]).toEqual({ unlisted: 0, foreign: 0 });
  });

  it("changes nothing when run again", async () => {
    const first = await seed(preview.client);
    const second = await seed(preview.client);

    expect(second.catalog).toBe("existing");
    expect(second.counts).toEqual(first.counts);
  });

  it("creates exactly the fixture profiles", async () => {
    const { rows } = await preview.client.query<{ user_id: string }>(
      "select user_id from profiles order by user_id",
    );
    expect(rows.map((row) => row.user_id)).toEqual(fixtureUserIds);
  });
});

describe("seed with a copied onboarding list", () => {
  let production: ScratchDatabase;
  let preview: ScratchDatabase;

  beforeAll(async () => {
    [production, preview] = await Promise.all([migratedDatabase(), migratedDatabase()]);
    await insertLabels(production.client);
    await production.client.query("delete from onboarding_labels where position > 2");
  });

  afterAll(async () => {
    await Promise.all([production?.drop(), preview?.drop()]);
  });

  it("keeps the copied list and adds no labels twice", async () => {
    const report = await seed(preview.client, production.client);

    expect(report.copied?.labels).toBe(55);
    expect(report.counts.labels).toBe(55);
    expect(report.counts.onboarding_labels).toBe(2);
  });
});

describe("seed after the pipeline synced labels", () => {
  let production: ScratchDatabase;
  let preview: ScratchDatabase;

  beforeAll(async () => {
    [production, preview] = await Promise.all([migratedDatabase(), migratedDatabase()]);
    await insertLabels(production.client);
    await production.client.query(await fixture("catalog"));
    await insertLabels(preview.client);
  });

  afterAll(async () => {
    await Promise.all([production?.drop(), preview?.drop()]);
  });

  it("copies production's product labels onto the same label ids", async () => {
    const report = await seed(preview.client, production.client);

    expect(report.catalog).toBe("copied");
    expect(report.copied?.labels).toBe(0);
    expect(report.copied?.product_labels).toBe(await count(production.client, "product_labels"));
    const query = "select id, slug from labels order by id";
    expect((await preview.client.query(query)).rows).toEqual(
      (await production.client.query(query)).rows,
    );
    expect(report.counts.labels).toBe(55);
  });
});

describe("seed on a database seeded before labels had fixed ids", () => {
  let database: ScratchDatabase;

  beforeAll(async () => {
    database = await migratedDatabase();
    await database.client.query(
      `insert into labels (id, slug, name, kind, status) values ('01900000-0000-7000-8000-00000000d001', 'minimal', 'Minimal', 'style', 'visible')`,
    );
  });

  afterAll(async () => {
    await database?.drop();
  });

  it("refuses, names the label, says to reset the database, and writes nothing", async () => {
    const error = seed(database.client);

    await expect(error).rejects.toBeInstanceOf(LabelIdConflictError);
    await expect(error).rejects.toThrow(
      /has minimal as 01a271f5-da85-75dd-a0ec-82e487872b5a, the database has minimal as 01900000-0000-7000-8000-00000000d001.*reset it/,
    );
    expect(await count(database.client, "labels")).toBe(1);
    expect(await count(database.client, "products")).toBe(0);
  });
});

describe("seed on a database with a real, onboarded user", () => {
  let database: ScratchDatabase;

  beforeAll(async () => {
    database = await migratedDatabase();
    await database.client.query(
      `with real as (
         insert into "user" ("name", "email", "emailVerified") values ('Real', 'real@example.com', true) returning "id"
       )
       insert into profiles (user_id, username, name) select "id", 'real.person', 'Real' from real`,
    );
  });

  afterAll(async () => {
    await database?.drop();
  });

  it("refuses and writes nothing", async () => {
    await expect(seed(database.client)).rejects.toThrow(
      "refusing to seed: the database has 1 users the seed did not create",
    );
    expect(await count(database.client, "products")).toBe(0);
    expect(await count(database.client, "profiles")).toBe(1);
  });
});

describe("seed on a database with a signed-in user who hasn't onboarded", () => {
  let database: ScratchDatabase;

  beforeAll(async () => {
    database = await migratedDatabase();
    await database.client.query(
      `insert into "user" ("name", "email", "emailVerified") values ('Real', 'signed.in@example.com', true)`,
    );
  });

  afterAll(async () => {
    await database?.drop();
  });

  it("refuses and writes nothing", async () => {
    await expect(seed(database.client)).rejects.toThrow(
      "refusing to seed: the database has 1 users the seed did not create",
    );
    expect(await count(database.client, "products")).toBe(0);
    expect(await count(database.client, "profiles")).toBe(0);
  });
});
