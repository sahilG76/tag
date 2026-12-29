# Orchestrator recap: 2026-12-28 19:50 EST

(True as of writing. Check Orca, Linear and GitHub before acting.)

Run: run_d47c2fce3edd

In flight: none. No workers are running and no app PRs are open.

Waiting on Sahil:
- The MVP walkthrough, sent 2026-12-28. It includes finalizing the welcome photos.
- Save sheet: with three boards, "New board" is hidden until the sheet is swiped up. Keep it, or make it visible?
- Renaming boards, and whether boards are reordered as a list or directly on the page.
- [#95](https://github.com/sahilG76/tag/pull/95), the Railway guard. waka runs it and brings Sahil the merge decision. Reviewed twice by the orchestrator: good to merge. After it merges, pull main and run `scripts/railway-names api production` once by its absolute path; it has only run against a stand-in. It should print names only.
- Gates not answered yet: merging on local iOS results when GitHub has no Mac; adding `load_catalog_copy.sql` to the CI `db` path filter; the CLAUDE.md line about the dev Explore screen; UI tests (SAH-124).

Done since the last recap:
- SAH-73, SAH-120 and SAH-121 (#78, #84, #82), and the taste API (#81).
- SAH-117, 122, 123, 125, 126 and 127, merged together as [#92](https://github.com/sahilG76/tag/pull/92). Proof is in the eight closed originals: #83, #85 to #91.
- SAH-128, welcome photos ([#96](https://github.com/sahilG76/tag/pull/96)).
- The Product Spec matches all of these.

Next up: fixes from the walkthrough. After that Apple enrollment (SAH-87), store permissions, including the welcome photos (SAH-85), backups (SAH-75), log retention (SAH-118), the Google sign-in name (SAH-119) and go-to-market (SAH-113). Deferred features are in SAH-101.

Notes:
- Sahil's way of working: the orchestrator demos every change itself, puts proof in the PR description and merges. It messages Sahil only for decision gates or a finished walkthrough. Up to 6 workers; before a 7th, ask waka.
- Don't use GitHub's "Update branch" or `gh pr update-branch`: it authors the merge commit with a different email. Rebase or merge in the worktree instead.
- The walkthrough demo runs from the main checkout (`scripts/friend-demo`, ports 3061 and 5461). After pulling changes to packages, run `pnpm install --frozen-lockfile` with `/opt/homebrew/opt/node@22/bin` on the PATH, or the demo API won't start.
- iOS checks on GitHub sometimes fail with "not acquired by Runner". Rerun them; it isn't the code.
- Never touch the "iPhone 17 Pro" simulator: it's Sahil's.
