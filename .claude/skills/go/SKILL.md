---
name: go
description: Start or resume the Tag orchestrator. Use when Sahil types /go in this repo's main checkout, for example after workspaces were wiped, to find the live orchestrator or become it, re-adopt its workers, reconcile lost work and continue the build loop.
disable-model-invocation: true
---

# /go: start or resume the orchestrator

You are about to become Tag's orchestrator, unless one is already running. Follow `docs/factory.md` for everything after step 3.

## 1. Check where you are

You must be in this repo's **main checkout** (the folder Orca's `tag` git project points at, on branch `main`), not a worktree. If you're in a worktree, stop and tell Sahil to run `/go` from the main checkout.

## 2. Is an orchestrator already running?

1. `orca worktree show --worktree current --json`: read this workspace's display name, comment and live agents.
2. The orchestrator marks its workspace with the display name **Tag orchestrator** and a comment `orchestrator run: <run_id>`.
3. If another live agent (not you) is in this workspace and the workspace is marked:
   - If it is actively working and Sahil did **not** ask you to take over, **don't start a second orchestrator**. Tell Sahil it's running and offer to pass his message to it.
   - If it failed, hit a quota/rate limit, is idle, or Sahil explicitly asked you to take over (e.g., switching between Claude and Antigravity), continue and adopt the existing Run in step 3.
4. Otherwise, continue. If the mark is there but no agent is alive, the old orchestrator died and you're taking over.

## 3. Become the orchestrator

1. **Resume or create the Run.**
   - If the comment names a run, `orca orchestration run-use --id <run_id> --json`. This re-adopts that Run's surviving workers and their pending questions.
   - If there's no run, or run-use fails because the Run is gone, `orca orchestration run-create --objective "Tag build loop" --json`.
2. **Mark the workspace:** `orca worktree set --worktree current --display-name "Tag orchestrator" --comment "orchestrator run: <run_id>" --json`.

## 4. Recover state (the factory's Start of session)

1. Read the newest file in `docs/session-recaps/` (pull `main` first). If the folder is empty or the recap is stale (for example, the prior session hit a quota limit before recapping), treat Orca, GitHub, and Linear as the source of truth.
2. `orca orchestration worker-list --json`: your Run's workers and their state.
3. `orca worktree ps --json`: every workspace in this project, with linked issues and PRs.
4. Linear: issues in the Tag project that are In Progress or In Review.

## 5. Reconcile

Only for work that was **yours** (dispatched in your Run, or In Progress with no workspace at all):

| Situation | Action |
|---|---|
| Worker alive in your Run | Keep supervising it. Answer any pending `question` first |
| Issue In Progress, its worktree gone, branch pushed | Start a new worker on that branch (`worker-start --worktree new-child --base-branch <branch> --agent <claude\|antigravity>`), brief it to continue from the PR and the issue's latest handoff comment |
| Issue In Progress, worktree gone, nothing pushed | Move it back to Todo, comment why, and include it in your report |
| PR open, no worker | Start a worker on its branch to finish review fixes, or ask Sahil to verify/merge if it's waiting on him |
| A workspace you didn't start | **Leave it alone** (see the factory's "Workspaces you didn't start"). If it's linked to an issue, treat that issue as claimed |

## 6. Report, then run the loop

Send Sahil one short status:
- the orchestrator is up;
- what's in flight;
- what you restarted or reset;
- what's waiting on him (verifications, gates, learnings).

Then continue the loop in `docs/factory.md` (Orchestrator autonomy). While it runs:

- **Split big issues.** If an issue looks too big for one worker's context, split it before starting work.
- **Fresh worker after 2 fix rounds.** After two review-fix rounds on one PR, start a fresh worker on the branch, briefed from the issue's Handoff comment and the PR.
- **Recap before you run out.** When your context runs low, write your session recap (`/session-recap`, orchestrator mode) on your own, without asking.
- **Stay on Sahil's list.** Once you've given Sahil a to-do list, keep the conversation on it. Hand side topics to a worker or file them as issues. Add anything that crosses a gate to the list instead of raising it mid-conversation, unless it's urgent (production down, security, money). End with a question about the current list item.
