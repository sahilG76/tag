# Web app

React Router v7 (framework mode), thin at MVP: Landing and Sign in now; invite pages, read-only profiles and boards next. No editing on web. See [MVP Tech Spec §8](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

## Commands

Run from `apps/web`, after `pnpm install`:

| Command | What it does |
|---|---|
| `pnpm dev` | Serve with reload on http://localhost:5173 |
| `pnpm build` / `pnpm start` | Build to `build/` / serve the build on `PORT` (default 3000) |
| `pnpm typecheck` | Generate route types, then `tsc` |
| `pnpm test` | Vitest |

`scripts/verify-web --page Landing` (from the repo root) builds the app, opens a page in headless Chrome and saves a screenshot to `.build/verify-web/out/`. `--url <origin>` opens a running web app instead, `--signed-in-as ava` opens the page signed in as a seeded person on a local API, and `--help` lists the rest.

## How it's built

- **Pages** are named as in [`docs/feature-map.md`](../../docs/feature-map.md) and listed in `app/routes.ts`.
- **Look:** CSS variables from `packages/tokens`, dark only.
- **Data:** TanStack Query hooks from `packages/contract` (`app/api.ts`), called in the browser on the web app's own origin. The server passes `/v1/*` and `/api/auth/*` on to the API (`app/api-proxy.server.ts`), so the browser never talks to the API directly.
- **Sign-in:** Google, through Better Auth's cookie session (`app/auth.ts`).
- **Sentry** (`app/monitoring.client.ts`) reports browser errors, with no traces, clicks or console output. `app/telemetry-scrubber.ts` strips query strings and fragments, replaces usernames and invite codes in every text, and cuts the user down to their id. A page or endpoint that puts something personal in its path needs a rule there.

## Environment

The `VITE_` variables are read at build time and end up in the browser, so they never hold secrets.

| Variable | Default | Meaning |
|---|---|---|
| `PORT` | `3000` | HTTP port of `pnpm start` |
| `API_ORIGIN` | `http://localhost:3000` | Where the server reaches the API. On Railway, the API's private address. Read when the server handles a request |
| `VITE_SENTRY_DSN` | unset | The Sentry project's DSN. Unset, Sentry is off |
| `VITE_SENTRY_ENVIRONMENT` | `development` | The environment errors are filed under. On Railway, the environment's name |
