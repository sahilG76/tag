# Seed

Fills a migrated database with a catalog and fixture people, so PR environments and local setups have something to look at. See [MVP Tech Spec §9.1](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

1. **Catalog.** When `CATALOG_SOURCE_URL` is set, copies the catalog tables listed in `catalog.ts` (`sources`, `labels`, `products`, `product_images`, `product_labels`, `onboarding_labels`) from that database. Nothing else is ever copied: no user tables and no label queues. Columns that exist on only one side are skipped, so a PR whose migrations are ahead of production still copies.
2. **Labels.** Adds every label in the pipeline's [`labels.yaml`](../../services/pipeline/src/tag_pipeline/labels.yaml) whose id and slug are both missing, as `visible` with the file's fixed id, and fills `onboarding_labels` in the file's order when it is empty.
3. **Fallback.** When the database still has no products (no source, or the source's catalog is empty), loads `fixtures/catalog.sql`, whose products use labels from step 2 by slug.
4. **People.** Loads `fixtures/users.sql`: four profiles (`ava`, `ben.k`, `cleo_m`, `dev`), two friendships, one pending request, boards and Tags. Tags point at whichever listed products the catalog has.

Everything runs in one transaction and keeps rows that already exist, so it is safe to rerun.

## Run it

Locally, from `db/`, against a migrated database:

```sh
DATABASE_URL=postgres://postgres:postgres@localhost:5432/tag?sslmode=disable pnpm migrate
DATABASE_URL=postgres://postgres:postgres@localhost:5432/tag?sslmode=disable pnpm seed
```

On Railway, `pnpm --filter @tag/db release` migrates, then seeds only when it is safe. Every check fails closed:

- `PRODUCTION_ENVIRONMENT_ID` is declared on `api` in `.railway/railway.ts`, and PR environments inherit it. The seed runs only when `RAILWAY_ENVIRONMENT_ID` is set and differs from it. Environment ids never change, unlike names.
- When `PRODUCTION_ENVIRONMENT_ID` is missing, it refuses to seed.
- The seed itself refuses any database that has users other than the fixture ones (anyone who signed in, onboarded or not), and writes nothing in that case.

`CATALOG_SOURCE_URL` is declared on the `api` service but not set yet: production Postgres is private to its environment, so PR environments cannot reach it. Until it is set, PR environments load the fixture catalog.

## Reset your local database

Labels have fixed ids from `labels.yaml`. A database seeded before that has the old fixture labels under other ids, so the seed (and the pipeline's `sync_labels`) refuses it and names the label. Production was never seeded, so only local and PR-environment databases can have this. Reset yours, then seed again:

```sh
psql postgres://postgres:postgres@localhost:5432/postgres -c "drop database tag with (force)" -c "create database tag"
DATABASE_URL=postgres://postgres:postgres@localhost:5432/tag?sslmode=disable pnpm migrate
DATABASE_URL=postgres://postgres:postgres@localhost:5432/tag?sslmode=disable pnpm seed
```

For a PR environment, delete its Postgres volume in Railway (or close and reopen the PR) so it starts empty.
