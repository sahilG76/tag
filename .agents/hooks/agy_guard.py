"""Antigravity PreToolUse hook adapter for Tag's Claude Code safety guards.

Translates Antigravity's ``run_command`` hook payload into the format expected
by ``.claude/hooks/guard_main.py`` and ``.claude/hooks/guard_railway.py``, runs
both scripts without duplicating their rules, and emits Antigravity's strict
``{"decision": ..., "reason": ...}`` JSON contract on stdout with exit code 0.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CLAUDE_HOOKS_DIR = REPO_ROOT / ".claude" / "hooks"
GUARD_MAIN = CLAUDE_HOOKS_DIR / "guard_main.py"
GUARD_RAILWAY = CLAUDE_HOOKS_DIR / "guard_railway.py"
HOOK_TIMEOUT_SECONDS = 10


def in_main_checkout(cwd: str) -> bool:
    """Tell whether a directory belongs to the repository's main checkout.

    Args:
        cwd: Directory to inspect with git.

    Returns:
        True when ``cwd`` is inside the checkout that owns the shared ``.git``
        directory, False for linked worktrees or git failures.
    """
    common = subprocess.run(
        ["git", "-C", cwd, "rev-parse", "--path-format=absolute", "--git-common-dir"],
        capture_output=True,
        text=True,
    )
    top = subprocess.run(
        ["git", "-C", cwd, "rev-parse", "--show-toplevel"],
        capture_output=True,
        text=True,
    )
    if common.returncode != 0 or top.returncode != 0:
        return False
    common_dir = common.stdout.strip()
    top_dir = top.stdout.strip()
    if not common_dir or not top_dir or os.path.basename(common_dir) != ".git":
        return False
    return os.path.realpath(os.path.dirname(common_dir)) == os.path.realpath(top_dir)


def resolve_cwd(payload: dict) -> str:
    """Determine the session directory from an Antigravity hook payload.

    Args:
        payload: Parsed JSON object received on stdin.

    Returns:
        The agent's ``cwd``, first workspace path, or repository root.
    """
    cwd = payload.get("cwd")
    if isinstance(cwd, str) and cwd:
        return cwd
    workspaces = payload.get("workspacePaths")
    if isinstance(workspaces, list) and workspaces and isinstance(workspaces[0], str) and workspaces[0]:
        return workspaces[0]
    return str(REPO_ROOT)


def fallback_decision(cwd: str) -> str:
    """Pick the fail-closed decision when a guard script cannot be evaluated.

    Args:
        cwd: Session directory used to distinguish orchestrator from worker.

    Returns:
        ``"ask"`` in the main checkout and ``"deny"`` everywhere else.
    """
    try:
        return "ask" if in_main_checkout(cwd) else "deny"
    except Exception:
        return "deny"


def run_hook(script: Path, claude_payload: dict, cwd: str) -> subprocess.CompletedProcess[str]:
    """Execute one Claude Code hook script with translated input.

    Args:
        script: Path to the Python hook script.
        claude_payload: Payload formatted for Claude Code's ``PreToolUse`` contract.
        cwd: Session directory exported as ``CLAUDE_PROJECT_DIR``.

    Returns:
        The completed subprocess result.
    """
    env = os.environ.copy()
    env["CLAUDE_PROJECT_DIR"] = cwd
    return subprocess.run(
        [sys.executable, str(script)],
        input=json.dumps(claude_payload),
        capture_output=True,
        text=True,
        env=env,
        timeout=HOOK_TIMEOUT_SECONDS,
    )


def decide(payload: dict) -> dict[str, str]:
    """Evaluate Tag's safety guards for an Antigravity ``PreToolUse`` event.

    Args:
        payload: Parsed JSON object received on stdin.

    Returns:
        A dictionary containing ``decision`` and, when blocked or prompted, ``reason``.
    """
    cwd = resolve_cwd(payload)
    tool_call = payload.get("toolCall") or {}
    args = tool_call.get("args") or {}
    command = args.get("CommandLine")
    if not isinstance(command, str):
        return {
            "decision": fallback_decision(cwd),
            "reason": "The guard adapter could not read toolCall.args.CommandLine, so it stopped this command.",
        }

    claude_payload = {
        "cwd": cwd,
        "tool_input": {
            "command": command,
        },
    }

    main_result = run_hook(GUARD_MAIN, claude_payload, cwd)
    if main_result.returncode != 0:
        reason = main_result.stderr.strip() or "Blocked by guard_main.py."
        return {"decision": "deny", "reason": reason}

    railway_result = run_hook(GUARD_RAILWAY, claude_payload, cwd)
    if railway_result.returncode != 0:
        return {
            "decision": fallback_decision(cwd),
            "reason": f"guard_railway.py exited with status {railway_result.returncode}.",
        }
    output = railway_result.stdout.strip()
    if output:
        parsed = json.loads(output)
        specific = parsed.get("hookSpecificOutput") or {}
        decision = specific.get("permissionDecision")
        reason = specific.get("permissionDecisionReason") or "Blocked by guard_railway.py."
        if decision in {"deny", "ask", "allow"}:
            return {"decision": decision, "reason": reason}
        return {
            "decision": fallback_decision(cwd),
            "reason": "guard_railway.py returned an unrecognized decision.",
        }

    return {"decision": "allow"}


def main() -> int:
    """Read an Antigravity hook payload from stdin and emit a JSON decision.

    Returns:
        Always 0 so Antigravity parses the JSON decision on stdout.
    """
    cwd = str(REPO_ROOT)
    try:
        payload = json.load(sys.stdin)
        if not isinstance(payload, dict):
            raise TypeError("hook payload must be a JSON object")
        cwd = resolve_cwd(payload)
        result = decide(payload)
    except Exception as error:
        result = {
            "decision": fallback_decision(cwd),
            "reason": f"The guard adapter could not check this command ({error}), so it stopped it.",
        }
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
