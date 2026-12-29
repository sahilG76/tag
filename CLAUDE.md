# Tag

Tag is a friends-only social shopping app. People save products from any store as **Tags**, organize them into **boards**, see what friends tag in an ad-free feed, and discover products in a rule-based Explore feed.

This file is self-contained on purpose. Worktree, cloud and CI sessions only see this repo.

## Sources of truth

- **Linear** (team `SAH`, project Tag) holds the specs and every issue: https://linear.app/sahbuilds/project/tag-e2c408dd7e24
  - [MVP Tech Spec](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de): architecture, data model, API, ranking, build plan
  - [MVP Product Spec](https://linear.app/sahbuilds/document/mvp-product-spec-0932d2131439): flows, states, decisions
  - [Costs & Guardrails](https://linear.app/sahbuilds/document/costs-and-guardrails-3c8543fb08e6): every vendor's cap and our in-code limits. Never change billing or limits
  - [Design canvas](https://claude.ai/artifact/6Kia5kJQgc8aazJ4gbwahR) · [Design system](https://claude.ai/artifact/PNy3uJt34ttxxGyhdgDmDG)
- Specs are edited in Linear, never copied into this repo. Link to them instead.
- Agents read specs in Linear through the Linear plugin (enabled in `.claude/settings.json`). Workers never edit spec documents: they propose changes to the orchestrator, which edits Linear.

## Terms

**product** = a catalog item from a store. **Tag** = one person's save of a product (one per person per product). **board** = a named, ordered set of Tags. **Tags** = your private list of every Tag. **label** = a style or category from our own list, attached to products by the pipeline.

## Layout

| Path | What | Language |
|---|---|---|
| `apps/ios/` | The full app (SwiftUI, iOS 26+) | Swift |
| `apps/web/` | Thin web app (React Router v7): invites, sign-in, read-only boards | TypeScript |
| `services/api/` | API (Hono) + sign-in (Better Auth). Writes user data only | TypeScript |
| `services/pipeline/` | Catalog import, images, LLM labeling, label growth, admin app (Streamlit). Writes catalog data only | Python (uv) |
| `packages/contract/` | `openapi.yaml` (generated from the API) + generated TS client | — |
| `packages/tokens/` | Design tokens → Swift + CSS (Style Dictionary) | — |
| `db/migrations/` | Plain SQL migrations (dbmate) | SQL |
| `db/seed/` | Catalog snapshot loader + fixtures for PR environments | — |
| `docs/` | `factory.md` (how the software factory runs), `feature-map.md` (every screen and route by name), repo-level session recaps | — |
| `scripts/` | Verification scripts workers and Sahil use to run and check changes (from SAH-72) | — |

Everything we run is hosted on Railway (api, web, pipeline-worker, pipeline-cron, admin, postgres), with one environment per PR.

## Build, test, run

Filled in per area as M0 lands (SAH-12 to SAH-19). Until then each area's README says what's there.

### Lint and format TypeScript

Biome lints and formats every TypeScript area from the root `biome.json`. Run from the repo root:

```sh
pnpm lint     # check lint, formatting and import order; CI runs this per area
pnpm format   # apply formatting and safe fixes
```

### Verify an iOS change

`scripts/verify-ios` builds the app from the current worktree, runs it in a simulator against an API, opens a screen by deep link and saves a screenshot to `.build/verify-ios/out/`:

```sh
scripts/verify-ios --screen Explore --api https://api-tag-pr-<n>.up.railway.app
scripts/verify-ios --screen Profile --api http://localhost:3000 --record
```

`--signed-in-as` opens the screen signed in as a seeded person (`ava`, `ben.k`, `cleo_m` or `dev`) until the app quits. It works only with an API on this Mac and refuses production and PR environments. Give it the `DATABASE_URL` and `BETTER_AUTH_SECRET` that API runs with, e.g. for `scripts/friend-demo`:

```sh
scripts/friend-demo start
DATABASE_URL=postgres://postgres@localhost:5461/tag_friend_demo BETTER_AUTH_SECRET="$(cat .build/friend-demo/secret)" \
  scripts/verify-ios --screen Friends --api http://localhost:3061 --signed-in-as ava
```

`start` loads production's products from the daily catalog copy. That needs the read-only key in `~/.config/tag/catalog-copy.env` (see `db/seed/README.md`); without it, products are made up and have no photos.

Screens are the tabs from `docs/feature-map.md` (`Friends`, `Explore`, `Profile`; debug builds show the dev Explore screen on Explore). `--record` also saves an `.mp4`; `--device`, `--wait` and `--skip-build` are in `--help`. Attach the files as Done-when evidence.

## Conventions

- **Table ownership:** the pipeline writes only catalog and label tables; the API writes only user tables. Each reads the other's. `jobs` is the one shared table (the API enqueues, the pipeline runs).
- **API changes are additive.** Never remove or rename a field; old iOS versions stay installed. `openapi.yaml` is generated from the API, never edited by hand, and CI fails if it's out of date.
- **One schema.** Change the database only through a dbmate migration in `db/migrations/`. TypeScript and Python types come from the schema.
- **Secrets** live in Railway variables. No secrets, keys, personal data or data dumps in the repo; the CI gitleaks job and GitHub push protection block them.
- **Analytics** identifies users by user id only. Never send names, emails or phone numbers to PostHog or Sentry.
- **Explore never labels taste** on cards. The only style label in the UI is on Tag detail, once saved.
- **Department follows what people pick.** Explore shows what they chose under "What do you usually browse?", plus unisex products and ones with no department. Nothing else is filtered by gender: search shows everything, with an optional Department filter.

## Comments and docstrings

**No inline comments.** Code explains itself through names, types and structure. Don't leave comments explaining a workaround, a nuanced decision or a TODO. If a decision needs explaining, it belongs in the PR description, the Linear issue, or a better design.

**The only comments allowed are conventions a tool requires,** for example:
- dbmate's `-- migrate:up` / `-- migrate:down` markers;
- linter or type-checker directives (`// eslint-disable-next-line <rule>`, `# type: ignore[<code>]`, `# noqa: <code>`), always naming the specific rule;
- Swift `// MARK: -` section markers;
- generated-file headers.

**Document public APIs with docstrings,** in each language's official style:

| Language | Style | Covers |
|---|---|---|
| Python | [Google style](https://sphinxcontrib-napoleon.readthedocs.io/en/latest/example_google.html) (Napoleon): summary line, then `Args:`, `Returns:`, `Raises:`, `Yields:` as needed | Modules, public classes, functions, methods |
| TypeScript | [TSDoc](https://tsdoc.org/) `/** … */`: summary, then `@param`, `@returns`, `@throws`, `@example` as needed | Exported functions, classes, types, Hono routes (with their Zod schemas carrying field descriptions for OpenAPI) |
| Swift | Swift markup for [DocC](https://www.swift.org/documentation/docc/) `///`: summary, then `- Parameters:`, `- Returns:`, `- Throws:` as needed | Public and internal types, functions, properties outside a single file |
| SQL | None in migrations beyond dbmate's markers. Describe tables and columns in the tech spec | — |

Private helpers whose name and signature say it all need no docstring.

## How we work

@docs/factory.md
