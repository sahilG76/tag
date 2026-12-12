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
| `docs/` | `workflow.md` (how we work), repo-level session recaps | — |

Everything we run is hosted on Railway (api, web, pipeline-worker, pipeline-cron, admin, postgres), with one environment per PR.

## Build, test, run

Filled in per area as M0 lands (SAH-12 to SAH-19). Until then each area's README says what's there.

## Conventions

- **Table ownership:** the pipeline writes only catalog and label tables; the API writes only user tables. Each reads the other's. `jobs` is the one shared table (the API enqueues, the pipeline runs).
- **API changes are additive.** Never remove or rename a field; old iOS versions stay installed. `openapi.yaml` is generated from the API, never edited by hand, and CI fails if it's out of date.
- **One schema.** Change the database only through a dbmate migration in `db/migrations/`. TypeScript and Python types come from the schema.
- **Secrets** live in Railway variables, never in the repo.
- **Analytics** identifies users by user id only. Never send names, emails or phone numbers to PostHog or Sentry.
- **Explore never labels taste** on cards. The only style label in the UI is on Tag detail, once saved.
- **No gender gating.** Department is product metadata and an optional search filter only.

## How we work

@docs/workflow.md
