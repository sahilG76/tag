# Contract

`openapi.yaml`, generated from the API (never edited by hand), plus the TypeScript client generated from it. The Swift client is generated from the same file by `apps/ios/Packages/APIClient`. See [MVP Tech Spec §5.1](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

## TypeScript client

`@tag/contract` exports:

| Export | What |
|---|---|
| `createApiClient({ baseUrl })` | [openapi-fetch](https://openapi-ts.dev/openapi-fetch/) client typed from `generated/schema.ts` |
| `createApiHooks(client)` | [openapi-react-query](https://openapi-ts.dev/openapi-react-query/) hooks (`useQuery`, `useMutation`, `queryOptions`) |
| `Schema<"Health">`, `paths`, `components`, `operations` | Generated types |

```ts
const api = createApiClient({ baseUrl: "http://localhost:3000" });
const { data } = await api.GET("/v1/health");
```

## Commands

Run from `packages/contract`:

| Command | What it does |
|---|---|
| `pnpm generate` | Write `generated/schema.ts` from `openapi.yaml` (openapi-typescript) |
| `pnpm check` | Exit 1 if `generated/` is stale |
| `pnpm typecheck` | `tsc` over source, generated types and tests |
| `pnpm test` | Vitest against a running API at `API_URL` (default `http://localhost:3000`) |

After an API change: `pnpm openapi:generate` at the root, then `pnpm generate` here, and commit both.

openapi-typescript needs the TypeScript 5 compiler API, so this package pins `typescript@^5` while the rest of the repo uses 7.
