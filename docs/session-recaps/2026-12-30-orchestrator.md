# Orchestrator recap: 2026-12-30 18:45 EST
(True as of writing. Check Orca, Linear and GitHub before acting.)

Run: run_d47c2fce3edd

In flight: nothing. No open PRs from this Run and no active workers.

Waiting on Sahil, whenever convenient. None of it blocks work:
- **Brands to add (optional).** Admin app, Sources, Bulk add Shopify brands. Sahil may do it later and doesn't mind if a few brands are missing, so don't chase it.
  ```
  onlyny.com
  fahertybrand.com
  portlandleathergoods.com
  ```
  onlyny.com was turned away by a bug, now fixed (SAH-165). The other two are suggested replacements for Bonobos and Telfar; their feeds are untested.
- **Pause Bonobos (optional)** in Sources: its import fails every night. telfar.net has no feed, so leave it out.
- Rename the Google sign-in app from "Tag Admin" to "Tag" (Google Auth Platform, Branding).
- Pick which Welcome photos to keep or swap.
- Try the friends features with a second account; the app should then open on Friends.

Done since last recap, all merged:
- App: PRs 107, 109, 117 (save sheet, rename boards, open on Friends, Add Tags photos) and 121 (photos-only Compact, filter chips, Profile load failures, forms and onboarding). Sahil tried 117 and 121 on the phone and approved them.
- Catalog and search: PRs 110 (300 products per store), 113, 114, 112 (`scripts/catalog-status`), 118 (its safeguards), 122 (bulk add checks a full page).

On Sahil's phone: the app as merged in PR 121. It is signed with a free Apple ID and stops opening after about a week, possibly from January 5; reinstall before then.

Next up:
1. SAH-138: the gaps not yet fixed (group I and leftovers) and its questions for Sahil, in the issue's two report comments.
2. Update the Product and Tech Specs in Linear with SAH-138's proposed edits and what shipped since. Add renaming to Board edit in `docs/feature-map.md`.
3. Resume SAH-139 (factory review).
4. The approved rewrite of old commit authors on main (Sahil runs the push).
5. Remove finished worktrees of this Run after checking them: sah-138, 152, 156, 157, 159, 161, 162, 163, 164, 165.

Notes:
- Only production contacts stores (pipeline README, Production only). Never test a store's feed from a Mac, and don't tell workers to.
- The December labeling budget is used up, so new products stay unlabeled until there is credit.
- CI builds with Xcode 26.6 and this Mac has 27.3. Pass closures, not method references, to a Binding's `set`: the older compiler crashes on them.
- `open -a Simulator` fails on this Mac with Xcode 27.3, which stops `scripts/verify-ios` (see SAH-148).
- Backlog: SAH-147, 148, 150, 160, 166.
