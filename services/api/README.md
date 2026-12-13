# API

TypeScript, Hono + @hono/zod-openapi, Kysely, Vitest against a real Postgres. Writes user data only. See [MVP Tech Spec §5](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

## Local setup (macOS)

```sh
brew install node@22 postgresql@17
export PATH="/opt/homebrew/opt/node@22/bin:/opt/homebrew/opt/postgresql@17/bin:$PATH"
corepack enable
brew services start postgresql@17
createdb tag_test
pnpm install
```

If `brew services` leaves Postgres stopped (`pg_isready` reports no response), start it directly:
`pg_ctl -D /opt/homebrew/var/postgresql@17 -l /opt/homebrew/var/log/postgresql@17.log start`.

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

## Routes

Every route is defined with `defineRoute` and registered on a `createRouter()` router (`src/routes/define-route.ts`) under `/v1`. `defineRoute` adds the shared `400` (`BadRequest`: `invalid_app_version` or `invalid_request`) and `426` responses to the spec and throws if a route declares its own; `createRouter` answers request validation failures with the `invalid_request` body. Requests without the header pass through; a header that is not `MAJOR.MINOR[.PATCH]` gets `400`.
