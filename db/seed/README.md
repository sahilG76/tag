# Seed

Fills a migrated database with production's products and fixture people, so PR environments and local setups look like the real app. See [MVP Tech Spec §9.1](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

1. **Catalog copy.** Downloads the copy of production's product tables that the pipeline saves every night (see [Catalog copy](../../services/pipeline/README.md#catalog-copy)) and loads it with [`load_catalog_copy.sql`](../../services/pipeline/src/tag_pipeline/load_catalog_copy.sql). The pipeline worker runs the same file once a day.
2. **Labels.** Writes the pipeline's [`labels.yaml`](../../services/pipeline/src/tag_pipeline/labels.yaml) over the copied labels, as the pipeline's `sync_labels` job does: missing labels are added as `visible` with the file's fixed id, names, kinds and definitions follow the file, statuses are kept, and `onboarding_labels` follows the file's order.
3. **Fallback.** When the database still has no products (no credentials, no copy yet, or a copy that didn't load), loads `fixtures/catalog.sql`, whose products use labels from step 2 by slug. The log says why.
4. **People.** Loads `fixtures/users.sql`: four profiles (`ava`, `ben.k`, `cleo_m`, `dev`), two friendships, one pending request, boards and Tags on listed products. Skipped once anyone else has signed in.

Everything runs in one transaction and is safe to rerun.

## What loading the copy does

- **Products** are updated in place by id, so Tags and boards keep pointing at them. One that is gone from production is deleted, or only unlisted when someone tagged it. Extra photos and product labels are replaced per product.
- **Labels** follow production, status and merges included. This branch's `labels.yaml` then wins on names, kinds and definitions, so a PR that edits it sees its edits. If it gives a slug another id than production has, the copy doesn't load and the log says so.
- **A source, product or label recreated in production under a new id** takes over its domain, store id or slug. The old row stays under a `replaced-` name while something may point to it.
- **A copy that lists fewer than half the products already shown is refused,** and what is there is kept. A database that lists nothing accepts any copy with listed products. If production really shrank that much, reset the database.
- **People** and everything they made are never written.
- **Columns** on only one side are skipped, so a PR's migrations can be ahead of production or behind it.
- **A database with import history is refused,** by the seed and by the load, because production always has some. In a test environment the deploy logs that and goes on; locally the seed fails.

## Run it

Locally, from `db/`, against a migrated database:

```sh
DATABASE_URL=postgres://postgres:postgres@localhost:5432/tag?sslmode=disable pnpm migrate
DATABASE_URL=postgres://postgres:postgres@localhost:5432/tag?sslmode=disable pnpm seed
```

For real products, put the copy's read-only key in `~/.config/tag/catalog-copy.env`, readable only by you (`chmod 600`). Without it you get the fixture catalog. The seed names any variable that is missing:

```sh
CATALOG_COPY_READ_BUCKET=
CATALOG_COPY_READ_ENDPOINT=
CATALOG_COPY_READ_REGION=
CATALOG_COPY_READ_ACCESS_KEY_ID=
CATALOG_COPY_READ_SECRET_ACCESS_KEY=
```

On Railway, `pnpm --filter @tag/db release` migrates, then seeds only when it is safe. Every check fails closed:

- `PRODUCTION_ENVIRONMENT_ID` is declared in `.railway/railway.ts`, and PR environments inherit it. The seed runs only when `RAILWAY_ENVIRONMENT_ID` is set and differs from it. Environment ids never change, unlike names.
- When `PRODUCTION_ENVIRONMENT_ID` is missing, it refuses to seed.

The `CATALOG_COPY_READ_*` variables are set by hand in production, as plain values that PR environments inherit. The key reads only the `catalog-copy` bucket. Nothing outside production can reach production's Postgres.

**PR environments created before the copy existed** keep their old fixture Tags, on made-up products without photos. Reset one as below to get real products everywhere.

## Reset your local database

Labels have fixed ids from `labels.yaml`. A database seeded before that has the old fixture labels under other ids, so the seed (and the pipeline's `sync_labels`) refuses it and names the label. Production was never seeded, so only local and PR-environment databases can have this. Reset yours, then seed again:

```sh
psql postgres://postgres:postgres@localhost:5432/postgres -c "drop database tag with (force)" -c "create database tag"
DATABASE_URL=postgres://postgres:postgres@localhost:5432/tag?sslmode=disable pnpm migrate
DATABASE_URL=postgres://postgres:postgres@localhost:5432/tag?sslmode=disable pnpm seed
```

For a PR environment, delete its Postgres volume in Railway (or close and reopen the PR) so it starts empty.
