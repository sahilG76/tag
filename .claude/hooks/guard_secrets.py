"""Claude Code PreToolUse hook that keeps secrets and data out of commits.

Before a Bash command that runs ``git commit``, scans every change it could
record (staged, unstaged and untracked files) with gitleaks using the repo's
``.gitleaks.toml``. Blocking means exiting with status 2 and a reason on stderr.
"""

import json
import platform
import re
import shutil
import subprocess
import sys

GITLEAKS_VERSION = "8.30.1"
RELEASES = f"https://github.com/gitleaks/gitleaks/releases/download/v{GITLEAKS_VERSION}"
LINUX_ARCHES = {"x86_64": "x64", "amd64": "x64", "aarch64": "arm64", "arm64": "arm64"}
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


def install_hint(system: str, machine: str) -> str:
    """Explain how to install the pinned gitleaks on this platform.

    Args:
        system: Operating system name, as ``platform.system()`` returns it.
        machine: CPU architecture, as ``platform.machine()`` returns it.

    Returns:
        The blocking message, with an install command for macOS or Linux.
    """
    reason = "Blocked: gitleaks is not installed, so this commit can't be checked for secrets."
    if system == "Darwin":
        return f"{reason} Install it with `brew install gitleaks`, then retry."
    tarball = f"gitleaks_{GITLEAKS_VERSION}_linux_{LINUX_ARCHES.get(machine.lower(), 'x64')}.tar.gz"
    checksums = f"gitleaks_{GITLEAKS_VERSION}_checksums.txt"
    command = (
        f'cd "$(mktemp -d)" && curl -sSfLO {RELEASES}/{tarball} -O {RELEASES}/{checksums}'
        f" && sha256sum -c --ignore-missing {checksums}"
        f" && tar -xzf {tarball} gitleaks && mkdir -p ~/.local/bin && install gitleaks ~/.local/bin/"
    )
    return f"{reason} Install the pinned release, checksum verified: `{command}`. Put ~/.local/bin on PATH, then retry."


def untracked_files(root: str) -> list[str]:
    """List untracked files that are not ignored, with names exactly as on disk.

    Args:
        root: Repository root.

    Returns:
        Repository-relative paths, unquoted even when they contain non-ASCII characters.
    """
    result = subprocess.run(
        ["git", "-C", root, "ls-files", "-z", "--others", "--exclude-standard"],
        capture_output=True,
        text=True,
    )
    return [path for path in result.stdout.split("\0") if path]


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
    return [
        ["git", "--pre-commit", "--staged", "."],
        ["git", "--pre-commit", "."],
        *(["dir", path] for path in untracked_files(root)),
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
        print(install_hint(platform.system(), platform.machine()), file=sys.stderr)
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
