# Migrations

Plain SQL migrations, applied with [dbmate](https://github.com/amacneil/dbmate). The base schema follows [MVP Tech Spec §3](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de). This is the only way the schema changes.

## Add a migration

Run from `db/`, with `DATABASE_URL` pointing at a local database (add `?sslmode=disable` for local Postgres):

```sh
pnpm exec dbmate --migrations-dir migrations new <name>   # writes migrations/<timestamp>_<name>.sql
pnpm migrate                                              # apply pending migrations
pnpm rollback                                             # undo the latest one
pnpm types                                                # regenerate the TypeScript and Python types
```

Each file has `-- migrate:up` and `-- migrate:down` sections, and the down section must undo the up section. Commit the regenerated types with the migration; CI fails when they are stale.

- Ids are `uuid` with `default uuidv7()` (Postgres 18).
- A column with a fixed set of values is `text` with `check (col in (...))`, never a Postgres enum. The type generator turns that list into a string-literal union and a `Literal`.
- The API reads products only through the views `catalog_products` and `catalog_product_images`, which apply hidden brands. To give it a new product column, recreate the view with that column and add it to `CatalogProducts` in `services/api/src/db.ts`.
- Changes are additive: old API versions keep running against the new schema.

## Where it runs

| Where | How |
|---|---|
| Railway (`production` and PR environments) | The `api` service's pre-deploy command, `pnpm --filter @tag/db release`, migrates before the new API starts |
| CI (`db` job) | Applies every migration to an empty database, rolls the latest back and reapplies it, then applies them on top of the base branch's seeded database |
| Locally | `pnpm --filter @tag/db migrate` |
