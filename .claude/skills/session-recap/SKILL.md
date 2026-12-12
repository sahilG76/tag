---
name: session-recap
description: Write a handoff so the next session can continue. Use when Sahil asks for a recap or handoff, or signals he's wrapping up ("done for now", "picking this up tomorrow"). In this repo it has two modes, orchestrator and worker.
---

# Session recap (repo)

Start with the date and time written, and a note that every claim was true then and may have moved on: check Orca, Linear and GitHub before acting on it. Link artifacts (issues, PRs, docs) instead of copying them. Never include secrets or personal details.

## Which mode

- **Orchestrator mode:** you're in the main checkout (the workspace marked "Tag orchestrator").
- **Worker mode:** you're in a worktree working one issue.

## Orchestrator mode: a file on `main`

Write `docs/session-recaps/YYYY-MM-DD-orchestrator.md` (add `-2`, `-3` for more than one a day), then commit it straight to `main` as a docs-only commit (`docs: orchestrator recap YYYY-MM-DD`) and push. This is the one exception to "never commit on `main`": a recap must be current for the next `/go`.

```
# Orchestrator recap: YYYY-MM-DD HH:MM <tz>
(True as of writing. Check Orca, Linear and GitHub before acting.)

Run: <run_id>
In flight:      SAH-n — worker state, PR link, what's next
Waiting on Sahil: verifications, gates, learnings (with links)
Done since last recap: SAH-n (PR links)
Reset or restarted: what and why
Next up: the next unblocked issues, in order
Notes: anything the next orchestrator should know
```

## Worker mode: a Linear comment, not a file

Post the handoff as one comment on your issue (`orca linear comment add --current --body-file <file> --json`). A new session in this worktree reads it in step 1 of Worker steps.

```
Handoff YYYY-MM-DD HH:MM <tz> (true as of writing)
Branch: <branch> · PR: <url or "not opened">
Done: …
Left: …
Blockers / open questions: …
How to resume: the next concrete step
```

After writing, tell the user where the handoff is.
