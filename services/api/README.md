# API

TypeScript, Hono + @hono/zod-openapi, Kysely, Vitest against a real Postgres. Writes user data only. See [MVP Tech Spec §5](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

## Local setup (macOS)

```sh
brew install node@22 postgresql@18
export PATH="/opt/homebrew/opt/node@22/bin:/opt/homebrew/opt/postgresql@18/bin:$PATH"
corepack enable
brew services start postgresql@18
createdb tag_test
pnpm install
```

Or run Postgres 18 with Docker: `docker compose up -d` from the repo root (user and password `postgres`, database `tag`). Then create the schema: see [`db/`](../../db/migrations/README.md).

If `brew services` leaves Postgres stopped (`pg_isready` reports no response), start it directly:
`pg_ctl -D /opt/homebrew/var/postgresql@18 -l /opt/homebrew/var/log/postgresql@18.log start`.

## Commands

Run from `services/api`:

| Command | What it does |
|---|---|
| `pnpm dev` | Serve with reload on `PORT` |
| `pnpm build` / `pnpm start` | Compile to `dist/` / serve the compiled build |
| `pnpm typecheck` | `tsc` over source, scripts and tests |
| `pnpm test` | Vitest against `DATABASE_URL` (default `postgres://localhost:5432/tag_test`) |
| `pnpm openapi:generate` | Write `packages/contract/openapi.yaml` from the routes |
| `pnpm openapi:check` | Exit 1 if `packages/contract/openapi.yaml` is stale |

The two `openapi:*` scripts also run from the repo root. Regenerate and commit the spec whenever a route or schema changes.

## Environment

| Variable | Default | Meaning |
|---|---|---|
| `DATABASE_URL` | required | Postgres connection URL |
| `MIN_APP_VERSION` | `0.0.0` | `MAJOR.MINOR[.PATCH]`; requests with a lower `X-App-Version` get `426`. Empty counts as unset |
| `PORT` | `3000` | HTTP port |
| `RAILWAY_ENVIRONMENT_ID` | set by Railway | With `PRODUCTION_ENVIRONMENT_ID`, decides whether developer-only routes are mounted |
| `PRODUCTION_ENVIRONMENT_ID` | from `.railway/railway.ts` | The production environment's id |
| `DEV_ROUTES` | unset | Off Railway only: `1` mounts developer-only routes. Any other value, or unset, leaves them off |

## Routes

Every route is defined with `defineRoute` and registered on a `createRouter()` router (`src/routes/define-route.ts`) under `/v1`. `defineRoute` adds the shared `400` (`BadRequest`: `invalid_app_version` or `invalid_request`) and `426` responses to the spec and throws if a route declares its own; `createRouter` answers request validation failures with the `invalid_request` body. Requests without the header pass through; a header that is not `MAJOR.MINOR[.PATCH]` gets `400`.

### Product routes

Both return the `ProductCard` shape (`src/routes/product-card.ts`): `id`, `title`, `brand`, `store`, `priceCents`, `currency`, `image` (key, size, blurhash), `tagged` and `available`.

- `GET /v1/dev/products` lists up to 100 listed seed products for the iOS app's developer-only Explore screen.
- `GET /v1/products/{id}` returns `ProductDetail` for Tag detail: the card plus `extraImages`, `department`, `fitNote`, `outPath` (the View at [store] link) and `styleLabel` (null until the viewer has tagged it). Unlisted products stay readable; an unknown id answers `404`.

### Developer-only routes

Both product routes are served without a session, so they are mounted only where `devRoutesEnabled` allows (`src/env.ts`), which fails closed. `GET /v1/products/{id}` moves out of this gate, behind a session, once sign-in exists.

- On Railway: only when `RAILWAY_ENVIRONMENT_ID` and `PRODUCTION_ENVIRONMENT_ID` are both set, non-empty and different, as in PR environments. Production answers `404`.
- Off Railway (no `RAILWAY_ENVIRONMENT_ID`): only with `DEV_ROUTES=1`, e.g. `DEV_ROUTES=1 pnpm dev`.

Anything else, including an empty `RAILWAY_ENVIRONMENT_ID`, leaves them off. They are in `openapi.yaml` so the generated clients have them.

Tests that read catalog tables need a migrated database: run `pnpm --filter @tag/db migrate` against `DATABASE_URL` first.
