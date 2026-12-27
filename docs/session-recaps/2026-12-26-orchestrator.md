# Orchestrator recap: 2026-12-26 20:30 EST

(True as of writing. Check Orca, Linear and GitHub before acting.)

Run: `run_d47c2fce3edd`. The older `run_70753edc0945` was taken over by an Antigravity session on Dec 25 and only has settled work.

## In flight

No worker is building right now. What's open is merging or waiting for tonight's import.

| Issue | PR | State | Next |
|---|---|---|---|
| SAH-102 delete a board | [#65](https://github.com/sahilG76/tag/pull/65) | Approved, `ios` job waiting for a macOS runner | Merge first |
| SAH-61 Friends screens | [#67](https://github.com/sahilG76/tag/pull/67), includes [#66](https://github.com/sahilG76/tag/pull/66) | Approved by Sahil. The red `ios` check is "not acquired by Runner", not a test failure; the suite passed locally | Merge second, then close #66 |
| SAH-109 color filter | [#70](https://github.com/sahilG76/tag/pull/70), includes [#69](https://github.com/sahilG76/tag/pull/69) | Approved by Sahil, look included | Merge third, then close #69 |
| SAH-73 daily product copy | [#76](https://github.com/sahilG76/tag/pull/76), draft | Review fixes are in. Conflicts with `main` since #77 merged | See "Tomorrow morning" |

The merges run from a script in the old session: one at a time, updating the branch and rerunning when no macOS runner is free. If that session is gone, merge them by hand in the order above. Each merge makes the others rerun their iOS jobs.

## Tomorrow morning

The nightly run starts at 07:00 UTC. Check in the pipeline-worker logs, or the admin app:

1. **Labeling** sent new batches (SAH-115). There is no cap of our own any more. Credit was $3.06 on Dec 26, and labeling pauses when it runs out. Tell Sahil when it does. The organization limit is $5 a month, so a refill in the same month also needs that raised.
2. **Colors** were filled in (#68).
3. **The product copy** was saved to the `catalog-copy` bucket (#75).

Then:

- **#76:** merge `main` into it, reset its PR environment, and show real products with photos, labels and colors, and no store or labeling calls in its logs. Mark it ready, merge, and run `railway config apply` again, which drops `CATALOG_SOURCE_URL` and adds `RELABEL_TO_VERSION`. Check in the plan that the reference from admin is accepted while the worker's value is unset. The read-only key values are already set on `api` and `pipeline-worker`.
- **SAH-73, last part:** `scripts/friend-demo` on the same copy, after #67.
- **Demo for Sahil:** install one build of `main` on his simulator and send two commands, production and a test environment. He checks signing out and in with his real Google account, the color filter, profile search, deleting a board, and that "View at" opens the exact product.

## Waiting on Sahil

Nothing blocks work tonight.

- The demo above, once it's ready.
- Undecided: merging on a passing local iOS run when GitHub has no macOS runner. He was asked and hasn't answered, so keep waiting for the runner.
- A small CI change: the `db` filter should also cover `load_catalog_copy.sql` (review of #76). It's an engineering-standards gate.
- `CLAUDE.md` still says debug builds show the developer Explore screen. That screen is gone since #57. Changing the file is a gate.

## Decisions since the last recap

- **App first.** The website (SAH-54), invites (SAH-58), label growth (SAH-53), phone codes, contacts and size filters are under "Deferred from MVP" (SAH-101). The website and invites work is saved on its branches, with Handoff comments on SAH-64 and SAH-58.
- **Test environments** are production, plus the change, minus real people. No permanent staging until an outage would really cost us.
- **Stores** show at most 1,000 products each, and labels are spread evenly across stores (SAH-105).
- **Order after the app is right:** Apple enrollment (SAH-87), store permissions (SAH-85), go-to-market (SAH-113). Backups (SAH-75), log retention (SAH-118) and the Google sign-in name (SAH-119) come before anyone outside signs up.
- **Merging:** Sahil lets the orchestrator merge approved work and verify behavior itself. Anything new he can see still goes to him first.

## Done since M0

M1 Catalog, M2 Accounts and M4 Explore & search passed their demos. M3 Tags & boards is complete once #65 merges, except sharing a board by link (website). The M5 Friends tab passed its demo; invites are deferred, and push needs Apple enrollment.

## Next up

1. SAH-114: debug builds remember their API environment and show a TEST badge.
2. SAH-117: editing your profile. Mock it up for Sahil's OK before building.
3. SAH-75: backups. Production's database was lost once already, on Dec 19.
4. SAH-116: a brainstorm with Sahil about the friends feed cards. A conversation, not a build.

## Notes for the next orchestrator

- **Talk to Sahil in plain product terms**, with issue and PR numbers only in parentheses. One question at a time.
- **Usage limits and the Mac sleeping** stop every worker. Run few workers, demo work first, and expect to nudge them awake.
- **Worker simulators open as windows on his screen.** Tell workers to boot one only when needed and to stay off his iPhone 17 Pro.
- **Reopening the app from its icon** goes back to production until SAH-114 is done.
- **Guard hooks** also block harmless commands whose text mentions committing or Railway addresses. Put that text in a file.
- **Railway volume and bucket ids are shared across environments.** Never delete one by id.
- The workspace `demo-self-check` isn't from this run. Leave it alone.
- Finished worktrees to remove once their PRs merge: `sah-44-profile-search`, `sah-61-fixes`, `sah-61-ios-friends`, `sah-109-color-filter`. `sah-115-labeling-limits` can go now. Keep `sah-73-catalog-copy`.
