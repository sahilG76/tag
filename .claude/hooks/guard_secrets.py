"""Claude Code PreToolUse hook that keeps secrets and data out of commits.

Before a Bash command that runs ``git commit``, finds the repository it commits
to (following ``cd`` and ``git -C``) and scans every change it could record
(staged, unstaged and untracked files) with gitleaks using the repo's
``.gitleaks.toml``. A target it can't resolve, an error or a timeout also blocks.
Blocking means exiting with status 2 and a reason on stderr.
"""

import json
import os
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

GITLEAKS_VERSION = "8.30.1"
RELEASES = f"https://github.com/gitleaks/gitleaks/releases/download/v{GITLEAKS_VERSION}"
LINUX_ARCHES = {"x86_64": "x64", "amd64": "x64", "aarch64": "arm64", "arm64": "arm64"}
BUDGET_SECONDS = 100
deadline = time.monotonic() + BUDGET_SECONDS
HOOK_CONFIG = Path(__file__).resolve().parents[2] / ".gitleaks.toml"
COMMIT = re.compile(r"\bgit\b.*\bcommit\b", re.DOTALL)
SEPARATORS = {"&&", "||", ";", "|", "&", "\n", ";;", "|&"}
SHELLS = {"bash", "sh", "zsh", "eval", "env", "xargs", "sudo", "command", "exec", "nohup", "time", "watch"}
GIT_OPTIONS_WITH_VALUE = {"-c", "--config-env", "--exec-path", "--namespace", "--super-prefix", "--list-cmds"}
KEYWORDS = {"if", "then", "else", "elif", "do", "while", "until", "!", "{", "}"}
UNSAFE_PATH = re.compile(r"[$`*?\[{]|^~")
SUBSTITUTION = re.compile(r"`|\$\(")
UNRESOLVED = (
    "Blocked: this command commits to a repository the secrets hook can't identify for sure, so it can't be scanned. "
    "Run the commit from inside the repo (`cd <literal path> && git commit ...` or `git -C <literal path> commit ...`)."
)
FAILED = "Blocked: the secrets scan failed before it could finish ({error}), so this commit isn't allowed. Retry it."
REASON = (
    "Blocked: gitleaks found a likely secret or key in this commit (findings above, redacted). "
    "Remove it; secrets live in Railway variables, never in the repo (CLAUDE.md, Conventions)."
)


def remaining() -> float:
    """Seconds left before the hook must give up and block.

    Returns:
        Time left in the hook's budget.

    Raises:
        TimeoutError: The budget is spent.
    """
    left = deadline - time.monotonic()
    if left <= 0:
        raise TimeoutError("the secrets scan ran out of time")
    return left


def git(cwd: str, *args: str) -> str:
    """Run a git command and return its trimmed standard output.

    Args:
        cwd: Directory to run git in.
        *args: Arguments passed to git.

    Returns:
        The command's standard output without surrounding whitespace.
    """
    result = subprocess.run(["git", "-C", cwd, *args], capture_output=True, text=True, timeout=remaining())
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
        check=True,
        timeout=remaining(),
    )
    return [path for path in result.stdout.split("\0") if path and not path.endswith("/")]


def gitleaks(root: str, *args: str) -> subprocess.CompletedProcess[str]:
    """Run gitleaks with redacted output and the repo's config, or this hook's when the repo has none.

    Args:
        root: Repository root, where gitleaks runs.
        *args: The gitleaks subcommand and its arguments.

    Returns:
        The finished process; a non-zero return code means a finding or an error.
    """
    config = Path(root) / ".gitleaks.toml"
    options = ["--config", str(config if config.is_file() else HOOK_CONFIG)]
    options += ["--redact", "--verbose", "--no-banner", "--log-level", "warn"]
    return subprocess.run(["gitleaks", *args, *options], cwd=root, capture_output=True, text=True, timeout=remaining())


def scan(root: str) -> subprocess.CompletedProcess[str] | None:
    """Scan every change a commit in ``root`` could record: staged, unstaged and untracked files.

    Untracked files are copied, with their relative paths, into one temporary
    directory so a single gitleaks run covers them however many there are.

    Args:
        root: Repository root.

    Returns:
        The first gitleaks run that failed, or None when every scan is clean.
    """
    for args in (["git", "--pre-commit", "--staged", "."], ["git", "--pre-commit", "."]):
        result = gitleaks(root, *args)
        if result.returncode != 0:
            return result
    untracked = untracked_files(root)
    if not untracked:
        return None
    with tempfile.TemporaryDirectory(prefix="guard-secrets-") as copy:
        for path in untracked:
            source = Path(root, path)
            if source.is_symlink() or not source.is_file():
                continue
            target = Path(copy, path)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, target)
        result = gitleaks(root, "dir", copy)
    return result if result.returncode != 0 else None


def resolve(cwd: str | None, path: str) -> str | None:
    """Resolve a literal directory argument against the current directory.

    Args:
        cwd: The directory the shell is in, or None when it is unknown.
        path: The argument as written.

    Returns:
        The absolute path, or None when it depends on expansion or an unknown directory.
    """
    if cwd is None or not path or UNSAFE_PATH.search(path):
        return None
    return os.path.normpath(os.path.join(cwd, path))


def commit_target(words: list[str], cwd: str | None) -> tuple[bool, str | None]:
    """Find out whether one simple command is a ``git commit`` and where it runs.

    Args:
        words: The command's words, with shell quoting removed.
        cwd: The directory the shell is in, or None when it is unknown.

    Returns:
        Whether the command commits, and the directory it commits in (None when it can't be known).
    """
    index = 0
    while index < len(words) and (
        words[index] in KEYWORDS or re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", words[index], re.DOTALL)
    ):
        if words[index].startswith("GIT_"):
            return True, None
        index += 1
    if index == len(words):
        return False, cwd
    if words[index] != "git":
        rest = words[index:]
        return "git" in rest and "commit" in rest[rest.index("git") :], None
    index += 1
    while index < len(words) and words[index].startswith("-"):
        option = words[index]
        if option == "-C" and index + 1 < len(words):
            cwd = resolve(cwd, words[index + 1])
            index += 2
        elif option in GIT_OPTIONS_WITH_VALUE:
            index += 2
        elif option.startswith(("--git-dir", "--work-tree")):
            return True, None
        else:
            index += 1
    return index < len(words) and words[index] == "commit", cwd


def commit_dirs(command: str, cwd: str) -> list[str | None]:
    """List the directories where a shell command runs ``git commit``.

    Follows ``cd`` and ``git -C`` with literal paths. Anything it can't follow
    for sure (expansions, ``cd`` without a path, a nested shell, a commit inside
    a command substitution, ``--git-dir``, ``GIT_*`` variables, unbalanced
    quotes) is listed as None.

    Args:
        command: The Bash command about to run.
        cwd: The session's working directory.

    Returns:
        One entry per commit found: its directory, or None when it can't be known.
    """
    lexer = shlex.shlex(command, posix=True, punctuation_chars="();<>|&\n")
    lexer.whitespace = " \t\r"
    lexer.whitespace_split = True
    try:
        tokens = list(lexer)
    except ValueError:
        return [None]
    found: list[str | None] = []
    stack: list[str | None] = []
    current: str | None = cwd
    words: list[str] = []
    for token in [*tokens, ";"]:
        operator = token.strip(" \t\r\n") or "\n"
        if operator not in SEPARATORS and operator not in {"(", ")"}:
            words.append(token)
            continue
        while words and words[0] in KEYWORDS:
            words.pop(0)
        substituted = next((index for index, word in enumerate(words) if SUBSTITUTION.search(word)), None)
        if substituted is not None and COMMIT.search(" ".join(words[substituted:])):
            found.append(None)
        elif words and words[0] in {"cd", "pushd", "popd"}:
            current = resolve(current, words[1]) if words[0] == "cd" and len(words) == 2 else None
        elif words and words[0] in SHELLS and COMMIT.search(" ".join(words)):
            found.append(None)
        elif words:
            commits, where = commit_target(words, current)
            if commits:
                found.append(where)
        words = []
        if operator == "(":
            stack.append(current)
        elif operator == ")" and stack:
            current = stack.pop()
    return found


def check(payload: dict[str, object]) -> int:
    """Decide whether the command in a hook payload may run.

    Args:
        payload: The PreToolUse payload Claude Code sends.

    Returns:
        2 to block the command, 0 to allow it.
    """
    tool_input = payload.get("tool_input")
    command = tool_input.get("command", "") if isinstance(tool_input, dict) else ""
    if not isinstance(command, str) or not COMMIT.search(command):
        return 0
    cwd = payload.get("cwd")
    dirs = commit_dirs(command, cwd if isinstance(cwd, str) and cwd else os.getcwd())
    if not dirs or any(directory is None or not os.path.isdir(directory) for directory in dirs):
        print(UNRESOLVED, file=sys.stderr)
        return 2
    roots = {git(directory, "rev-parse", "--show-toplevel") for directory in dirs if directory} - {""}
    if roots and shutil.which("gitleaks") is None:
        print(install_hint(platform.system(), platform.machine()), file=sys.stderr)
        return 2
    for root in sorted(roots):
        result = scan(root)
        if result is not None:
            print(result.stdout + result.stderr, file=sys.stderr)
            print(REASON, file=sys.stderr)
            return 2
    return 0


def main() -> int:
    """Read the hook payload from stdin and decide whether to block the command.

    Any error or timeout blocks, so the hook never lets a commit through unscanned.

    Returns:
        2 to block the command, 0 to allow it.
    """
    global deadline
    deadline = time.monotonic() + BUDGET_SECONDS
    try:
        return check(json.load(sys.stdin))
    except Exception as error:
        print(FAILED.format(error=error), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
