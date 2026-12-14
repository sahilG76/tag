"""Claude Code PreToolUse hook that keeps secrets and data out of commits.

Before a Bash command that runs ``git commit``, scans every change it could
record (staged, unstaged and untracked files) with gitleaks using the repo's
``.gitleaks.toml``. Blocking means exiting with status 2 and a reason on stderr.
"""

import json
import re
import shutil
import subprocess
import sys

MISSING = (
    "Blocked: gitleaks is not installed, so this commit can't be checked for secrets. Run `brew install gitleaks`."
)
REASON = (
    "Blocked: gitleaks found a likely secret or key in this commit (findings above, redacted). "
    "Remove it; secrets live in Railway variables, never in the repo (CLAUDE.md, Conventions)."
)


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


def gitleaks(root: str, *args: str) -> subprocess.CompletedProcess[str]:
    """Run gitleaks with the repo's config and redacted output.

    Args:
        root: Repository root, where ``.gitleaks.toml`` lives.
        *args: The gitleaks subcommand and its arguments.

    Returns:
        The finished process; a non-zero return code means a finding or an error.
    """
    options = ["--config", f"{root}/.gitleaks.toml", "--redact", "--verbose", "--no-banner", "--log-level", "warn"]
    return subprocess.run(
        ["gitleaks", *args, *options],
        cwd=root,
        capture_output=True,
        text=True,
    )


def scans(root: str) -> list[list[str]]:
    """List the gitleaks scans that cover every change a commit could record.

    Args:
        root: Repository root.

    Returns:
        gitleaks argument lists: staged changes, unstaged changes, then each untracked file.
    """
    untracked = git(root, "ls-files", "--others", "--exclude-standard").splitlines()
    return [
        ["git", "--pre-commit", "--staged", "."],
        ["git", "--pre-commit", "."],
        *(["dir", path] for path in untracked if path),
    ]


def main() -> int:
    """Read the hook payload from stdin and decide whether to block the command.

    Returns:
        2 to block the command, 0 to allow it.
    """
    payload = json.load(sys.stdin)
    command = payload.get("tool_input", {}).get("command", "")
    if not re.search(r"\bgit\b.*\bcommit\b", command):
        return 0
    root = git(payload.get("cwd") or ".", "rev-parse", "--show-toplevel")
    if not root:
        return 0
    if shutil.which("gitleaks") is None:
        print(MISSING, file=sys.stderr)
        return 2
    for args in scans(root):
        result = gitleaks(root, *args)
        if result.returncode != 0:
            print(result.stdout + result.stderr, file=sys.stderr)
            print(REASON, file=sys.stderr)
            return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
