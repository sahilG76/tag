"""Claude Code PreToolUse hook that keeps agents off ``main`` and other addresses off commits.

Blocks commits made on ``main`` and pushes that would update ``main``, unless
every change involved is under ``docs/session-recaps/`` (the orchestrator's
recap commit). Also blocks merges and commits that would carry an address other
than the allowed one (``guard_email.py``). Blocking means exiting with status 2
and a reason on stderr.
"""

from __future__ import annotations

import json
import re
import subprocess
import sys

import guard_email

RECAPS = "docs/session-recaps/"
REASON = (
    "Blocked: agents never commit on or push to main. Work on a worktree branch and "
    "open a PR (docs/factory.md). Only orchestrator recap files in docs/session-recaps/ "
    "may go straight to main."
)
UNCHECKED_REASON = "Blocked: the commit address guard could not check this command ({error}). Rewrite it more plainly."


def git(cwd: str, *args: str) -> str:
    """Run a git command and return its trimmed standard output.

    Args:
        cwd: Directory to run git in.
        *args: Arguments passed to git.

    Returns:
        The command's standard output without surrounding whitespace.
    """
    result = subprocess.run(["git", "-C", cwd, *args], capture_output=True, text=True)
    return result.stdout.strip()


def only_recaps(paths: list[str]) -> bool:
    """Tell whether every path is an orchestrator recap file.

    Args:
        paths: Repository-relative file paths.

    Returns:
        True when the list is non-empty and every path is under ``docs/session-recaps/``.
    """
    return bool(paths) and all(path.startswith(RECAPS) for path in paths)


def changed_paths(cwd: str) -> list[str]:
    """List every staged, modified or untracked path in the working tree.

    Args:
        cwd: Repository directory.

    Returns:
        Repository-relative paths reported by ``git status``.
    """
    lines = git(cwd, "status", "--porcelain", "--untracked-files=all").splitlines()
    return [line[3:].split(" -> ")[-1] for line in lines if line]


def pushes_main(command: str, branch: str) -> bool:
    """Tell whether a shell command contains a git push that would update ``main``.

    Args:
        command: The shell command about to run.
        branch: The currently checked-out branch.

    Returns:
        True when a push targets ``main`` explicitly or runs while on ``main``.
    """
    for segment in re.split(r"&&|\|\||;|\|", command):
        if re.search(r"\bgit\b.*\bpush\b", segment):
            if branch == "main" or re.search(r"(^|[\s:])(refs/heads/)?main(\s|$)", segment):
                return True
    return False


def address_refusal(command: str, cwd: str) -> str | None:
    """Ask the address rules about a command, refusing it when they fail.

    Args:
        command: The shell command about to run.
        cwd: The session's working directory.

    Returns:
        Why the command is refused, or None to allow it.
    """
    try:
        return guard_email.refusal(command, cwd)
    except Exception as error:
        return UNCHECKED_REASON.format(error=type(error).__name__)


def main() -> int:
    """Read the hook payload from stdin and decide whether to block the command.

    Returns:
        2 to block the command, 0 to allow it.
    """
    payload = json.load(sys.stdin)
    command = payload.get("tool_input", {}).get("command", "")
    cwd = payload.get("cwd") or "."
    refused = address_refusal(command, cwd)
    if refused:
        print(refused, file=sys.stderr)
        return 2
    if not re.search(r"\bgit\b", command):
        return 0
    branch = git(cwd, "rev-parse", "--abbrev-ref", "HEAD")
    pending = changed_paths(cwd)
    if branch == "main" and re.search(r"\bgit\b.*\bcommit\b", command) and not only_recaps(pending):
        print(REASON, file=sys.stderr)
        return 2
    if pushes_main(command, branch):
        outgoing = git(cwd, "diff", "--name-only", "origin/main...HEAD").splitlines() + pending
        if outgoing and not only_recaps(outgoing):
            print(REASON, file=sys.stderr)
            return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
