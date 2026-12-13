# Seed

Fills a migrated database with a catalog and fixture people, so PR environments and local setups have something to look at. See [MVP Tech Spec §9.1](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

1. **Catalog.** When `CATALOG_SOURCE_URL` is set, copies the catalog tables listed in `catalog.ts` (`sources`, `labels`, `products`, `product_images`, `product_labels`, `onboarding_labels`) from that database. Nothing else is ever copied: no user tables and no label queues. Columns that exist on only one side are skipped, so a PR whose migrations are ahead of production still copies.
2. **Fallback.** When the database still has no products (no source, or the source's catalog is empty), loads `fixtures/catalog.sql`.
3. **People.** Loads `fixtures/users.sql`: four profiles (`ava`, `ben.k`, `cleo_m`, `dev`), two friendships, one pending request, boards and Tags. Tags point at whichever listed products the catalog has.

Everything runs in one transaction and keeps rows that already exist, so it is safe to rerun.

## Run it

Locally, from `db/`, against a migrated database:

```sh
DATABASE_URL=postgres://postgres:postgres@localhost:5432/tag?sslmode=disable pnpm migrate
DATABASE_URL=postgres://postgres:postgres@localhost:5432/tag?sslmode=disable pnpm seed
```

On Railway, `pnpm --filter @tag/db release` migrates and then seeds only when `RAILWAY_ENVIRONMENT_NAME` is a PR environment (`<project>-pr-<number>`). It never seeds `production`.

`CATALOG_SOURCE_URL` is declared on the `api` service but not set yet: production Postgres is private to its environment, so PR environments cannot reach it. Until it is set, PR environments load the fixture catalog.
