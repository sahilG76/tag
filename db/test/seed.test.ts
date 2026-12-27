import { gzipSync } from "node:zlib";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { loadCatalogCopy } from "../seed/catalog.js";
import { LabelIdConflictError } from "../seed/labels.js";
import { fixtureUserIds, seed } from "../seed/seed.js";
import { count, migratedDatabase, type ScratchDatabase } from "./databases.js";

const store = "01900000-0000-7000-8000-000000000001";
const minimal = "01a271f5-da85-75dd-a0ec-82e487872b5a";
const productIds = Array.from(
  { length: 12 },
  (_, n) => `01900000-0000-7000-8000-0000000001${String(n + 10)}`,
);

const copyColumns = {
  sources: ["id", "kind", "name", "domain", "status"],
  labels: ["id", "slug", "name", "kind", "status"],
  products: [
    "id",
    "source_id",
    "external_id",
    "title",
    "store_name",
    "url",
    "price_cents",
    "currency",
    "listed",
    "image_key",
    "label_ids",
  ],
  product_images: ["product_id", "position", "key", "w", "h"],
  product_labels: ["product_id", "label_id", "weight", "label_version"],
  onboarding_labels: ["position", "label_id"],
};

function catalogCopy(products: string[] = productIds): Buffer {
  const rows: Record<keyof typeof copyColumns, object[]> = {
    sources: [
      { id: store, kind: "shopify", name: "Shop", domain: "shop.example.com", status: "active" },
    ],
    labels: [{ id: minimal, slug: "minimal", name: "Minimal", kind: "style", status: "visible" }],
    products: products.map((id) => ({
      id,
      source_id: store,
      external_id: id,
      title: `Linen "shirt" é ${id}`,
      store_name: "Shop",
      url: "https://shop.example.com/products/shirt",
      price_cents: 1000,
      currency: "USD",
      listed: true,
      image_key: `p/${id}`,
      label_ids: [minimal],
    })),
    product_images: products.map((id) => ({ product_id: id, position: 1, key: "p/x", w: 1, h: 2 })),
    product_labels: products.map((id) => ({
      product_id: id,
      label_id: minimal,
      weight: 0.7,
      label_version: 1,
    })),
    onboarding_labels: [{ position: 1, label_id: minimal }],
  };
  const lines = [
    { format: 1, created_at: "2026-12-26T08:00:00Z", tables: copyColumns },
    ...Object.entries(rows).map(([table, tableRows]) => ({ table, rows: tableRows })),
  ];
  return gzipSync(lines.map((line) => `${JSON.stringify(line)}\n`).join(""));
}

function scratch(): () => ScratchDatabase {
  let database: ScratchDatabase | undefined;
  beforeAll(async () => {
    database = await migratedDatabase();
  });
  afterAll(async () => {
    await database?.drop();
  });
  return () => {
    if (!database) throw new Error("the scratch database is not ready");
    return database;
  };
}

async function signIn(database: ScratchDatabase): Promise<void> {
  await database.client.query(
    `insert into "user" ("name", "email", "emailVerified") values ('Tester', 'tester@example.com', true)`,
  );
}

describe("seed with a catalog copy", () => {
  const database = scratch();

  it("loads the copy, and puts the fixture people's Tags on its products", async () => {
    const report = await seed(database().client, catalogCopy());

    expect(report).toMatchObject({ catalog: "copied", copyError: null, people: true });
    expect(report.counts).toMatchObject({
      sources: 1,
      products: 12,
      product_labels: 12,
      labels: 55,
      onboarding_labels: 1,
      tags: 10,
      board_items: 9,
    });
  });

  it("adds no Tags or board items when a later copy has other products", async () => {
    const report = await seed(database().client, catalogCopy(productIds.slice(6)));

    expect(report.counts).toMatchObject({ tags: 10, board_items: 9 });
    const { rows } = await database().client.query<{ listed: number }>(
      "select count(*)::int as listed from products where listed",
    );
    expect(rows[0]?.listed).toBe(6);
  });

  it("keeps loading, and keeps everyone, once a tester has signed in", async () => {
    await signIn(database());

    const report = await seed(database().client, catalogCopy());

    expect(report).toMatchObject({ catalog: "copied", copyError: null, people: false });
    expect(await count(database().client, "user")).toBe(5);
    expect(report.counts).toMatchObject({ profiles: 4, tags: 10, board_items: 9 });
  });

  it("reports a copy that doesn't load, and keeps the catalog", async () => {
    const report = await seed(database().client, Buffer.from("not a gzip file"));

    expect(report.catalog).toBe("existing");
    expect(report.copyError).toBeInstanceOf(Error);
    expect(report.counts.products).toBe(12);
  });
});

describe("seed with a copy that doesn't load on an empty database", () => {
  const database = scratch();

  it("falls back to the fixture catalog", async () => {
    const report = await seed(database().client, catalogCopy([]));

    expect(report.catalog).toBe("fixtures");
    expect(report.copyError?.message).toMatch("no listed products");
    expect(report.counts.tags).toBeGreaterThan(0);
  });
});

describe("seed", () => {
  let preview: ScratchDatabase;

  beforeAll(async () => {
    preview = await migratedDatabase();
  });

  afterAll(async () => {
    await preview?.drop();
  });

  it("falls back to fixture catalog rows without a catalog copy", async () => {
    const report = await seed(preview.client);

    expect(report.catalog).toBe("fixtures");
    expect(report.copyError).toBeNull();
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

describe("seed on a database with import history, as production has", () => {
  const database = scratch();

  it("refuses and writes nothing", async () => {
    await database().client.query(
      `with source as (
         insert into sources (kind, name, domain) values ('shopify', 'Real', 'real.example.com') returning id
       )
       insert into import_runs (source_id, started_at, seen, dropped, inserted, changed, invalid, unavailable)
       select id, now(), 1, 1, 1, 1, 1, 1 from source`,
    );

    await expect(seed(database().client, catalogCopy())).rejects.toThrow("import history");
    await expect(
      database()
        .client.query("begin")
        .then(() => loadCatalogCopy(database().client, catalogCopy())),
    ).rejects.toThrow("import history");
    await database().client.query("rollback");
    for (const table of ["products", "labels", "user"])
      expect(await count(database().client, table)).toBe(0);
  });
});

describe("seed on an empty database where someone signed in", () => {
  const database = scratch();

  it("loads products and adds no fixture people", async () => {
    await signIn(database());

    const report = await seed(database().client, catalogCopy());

    expect(report).toMatchObject({ catalog: "copied", people: false });
    expect(report.counts).toMatchObject({ products: 12, profiles: 0, tags: 0 });
  });
});
