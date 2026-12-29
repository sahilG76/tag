"""Addresses allowed on Tag commits, and the CI check that new commits use only those.

CI runs this file with the revisions to check, in ``git log`` syntax:
``python3 .claude/hooks/commit_emails.py <head> --not <base>``. The repo is
public, so nothing here prints an address it rejects.
"""

from __future__ import annotations

import re
import subprocess
import sys

ALLOWED = "41550166+sahilG76@users.noreply.github.com"
GITHUB = "noreply@github.com"
ANTHROPIC = "noreply@anthropic.com"

COMMITTERS = {ALLOWED, GITHUB}
TRAILERS = {ALLOWED, ANTHROPIC}
TRAILER = re.compile(r"^\s*[\w-]+-by:(.*)$", re.IGNORECASE | re.MULTILINE)
ADDRESS = re.compile(r"[^\s<>]+@[^\s<>]+")
FIX = (
    f"Every commit needs {ALLOWED} as its author and committer. {GITHUB} may be the committer, "
    f"and {ANTHROPIC} may be a co-author. The rejected addresses are left out because this log is public.\n"
    "On a pull request: recreate the commits with the allowed address on a new branch. To update a branch, "
    "run `git fetch origin && git merge origin/main` in the worktree instead of using GitHub.\n"
    "On main: the address is already public. Tell Sahil; never rewrite history without his approval."
)


def problems(parents: str, author: str, committer: str, message: str) -> list[str]:
    """List what is wrong with one commit's addresses.

    Args:
        parents: Hashes of the commit's parents, separated by spaces.
        author: The author's address.
        committer: The committer's address.
        message: The whole commit message.

    Returns:
        One description per problem, without the address, empty when there are none.
    """
    found = []
    if author != ALLOWED:
        found.append("its author has another address")
    if committer not in COMMITTERS:
        found.append("its committer has another address")
    if committer == GITHUB and len(parents.split()) > 1:
        found.append("it is a merge made on GitHub, such as by the Update branch button")
    if any(address not in TRAILERS for line in TRAILER.findall(message) for address in ADDRESS.findall(line)):
        found.append("its message credits someone with another address")
    return found


def main(revisions: list[str]) -> int:
    """Check every commit in a range and report the ones with other addresses.

    Args:
        revisions: Revision arguments for ``git log``.

    Returns:
        1 when any commit is rejected or git cannot read the range, else 0.
    """
    log = subprocess.run(
        ["git", "log", "-z", "--format=%h%n%P%n%ae%n%ce%n%B", *revisions, "--"],
        capture_output=True,
        text=True,
        errors="replace",
    )
    if log.returncode != 0:
        print("::error::git could not read the commits to check.")
        return 1
    commits = [entry.split("\n", 4) for entry in log.stdout.split("\0") if entry]
    rejected = [
        f"::error::Commit {commit}: {problem}."
        for commit, *details in commits
        for problem in problems(*details)
    ]
    print(f"Checked {len(commits)} commits.")
    if rejected:
        print("\n".join([*rejected, FIX]))
    return 1 if rejected else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
