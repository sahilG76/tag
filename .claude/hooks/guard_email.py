"""Rules that keep any address but the allowed one off Tag commits.

``guard_main.py`` asks :func:`refusal` about every Bash command. It refuses
merges that let GitHub pick the account's default address, commits GitHub would
write itself, and git identities other than the allowed address.

It sees only the command an agent runs. What a script file, an alias or an
unexpanded variable does is invisible to it; ``commit_emails.py`` catches those
commits in CI.
"""

from __future__ import annotations

import os
import re
import subprocess
from collections.abc import Iterator

from commit_emails import ALLOWED
from guard_railway import (
    ASSIGNMENT,
    HTTP_CLIENTS,
    INTERPRETER,
    NON_EXECUTING,
    SHELLS,
    drop_inert_heredocs,
    reads_hosts,
    reads_stdin,
    segments,
    shell_script,
    strip_comments,
    substitutions,
    tokenize,
    unwrap,
)

MERGE_REASON = (
    "Blocked: this merge would put the GitHub account's default address on a public commit. Merge with:\n"
    f"gh pr merge <number> --squash --author-email {ALLOWED}"
)
GITHUB_COMMIT_REASON = (
    "Blocked: GitHub would write this commit with the account's default address, and this repo is public. "
    "To update a branch, run this in its worktree:\n"
    "git fetch origin && git merge origin/main && git push\n"
    "To merge a pull request, run:\n"
    f"gh pr merge <number> --squash --author-email {ALLOWED}"
)
IDENTITY_REASON = (
    "Blocked: commits in this public repo use one address, as author and as committer. Leave out any other "
    "--author, -c, environment variable or git config value. If git is set up with another address, run "
    "this on its own first:\n"
    f"git config user.email {ALLOWED}"
)

IDENTITY_KEYS = {"user.email", "author.email", "committer.email"}
FORWARDED_CONFIG = ("user.", "author.", "committer.", "include")
FORWARDED_ENV = re.compile(r"(GIT_CONFIG\w*|GIT_(AUTHOR|COMMITTER)_EMAIL|EMAIL)=")
IDENTITY_ENV = re.compile(r"GIT_(AUTHOR|COMMITTER)_EMAIL=")
CONFIG_ENV = re.compile(r"GIT_CONFIG_(KEY_\d+|PARAMETERS)=.*\b(user|author|committer)\.email", re.IGNORECASE)
COMMITTING = {"commit", "merge", "pull", "rebase", "cherry-pick", "revert", "am", "commit-tree"}
GIT_VALUE_FLAGS = {"-C", "-c", "--config-env", "--git-dir", "--work-tree", "--namespace"}
CONFIG_READS = {"get", "list", "--get", "--get-all", "--get-regexp", "--list", "-l"}
CONFIG_UNSETS = {"unset", "--unset", "--unset-all"}

GH_VALUE_FLAGS = {"-R", "--repo", "--hostname"}
GH_API_FIELDS = ("-f", "-F", "--field", "--raw-field", "--input")
GH_API_VALUE_FLAGS = {
    *GH_API_FIELDS,
    *("-X", "--method", "-H", "--header", "-q", "--jq", "-t", "--template"),
    *("-p", "--preview", "--cache", "--hostname"),
}
SQUASH = re.compile(r"--squash(=true)?|-[dmr]*s.*")
GITHUB_COMMIT_PATHS = re.compile(
    r"(^|/)(pulls/[^/]+/(merge|update-branch)|merges|merge-upstream|contents/.+|git/commits)/?(\?|$)"
)
GITHUB_COMMIT_MUTATIONS = re.compile(
    r"\b(mergePullRequest|enablePullRequestAutoMerge|enqueuePullRequest|updatePullRequestBranch"
    r"|mergeBranch|createCommitOnBranch|revertPullRequest)\b"
)

GAP = r"[\s\"',]+"
EMBEDDED_PR = re.compile(rf"\bgh{GAP}pr{GAP}(merge|update-branch|revert)\b([^\n;|&]*)")
EMBEDDED_WORD = re.compile(r"[^\s\"',\[\]()]+")
EMBEDDED_IDENTITY = re.compile(
    r"(?:GIT_(?:AUTHOR|COMMITTER)_EMAIL|\b(?:user|author|committer)\.email|--author\b[^\n<]*<)"
    r"\W*([\w.+-]+@[\w.-]+)",
    re.IGNORECASE,
)


def option_values(args: list[str], name: str, cluster: str) -> Iterator[str]:
    """Yield every value given to an option.

    Args:
        args: Command arguments.
        name: The long option. Abbreviations count, because git accepts them.
        cluster: Pattern for the short option and the flags that may be joined
            before it, such as ``-[ds]*A``.

    Yields:
        Each value, whether separate, joined or after ``=``.
    """
    for index, arg in enumerate(args):
        following = args[index + 1] if index + 1 < len(args) else ""
        long, equals, value = arg.partition("=")
        short = re.match(cluster, arg)
        if len(long) > 3 and name.startswith(long):
            yield value if equals else following
        elif short:
            yield arg[short.end() :].lstrip("=") or following


def positionals(args: list[str], value_flags: set[str]) -> list[str]:
    """List the arguments that are neither flags nor values of flags.

    Args:
        args: Command arguments.
        value_flags: Flags that take the next argument as their value.

    Returns:
        The positional arguments in order.
    """
    result = []
    skip = False
    for arg in args:
        if skip:
            skip = False
        elif arg in value_flags:
            skip = True
        elif not arg.startswith("-"):
            result.append(arg)
    return result


def merge_refusal(args: list[str]) -> str | None:
    """Judge the arguments of ``gh pr merge``.

    Args:
        args: Every argument after ``gh``.

    Returns:
        Why it is refused, or None for a squash with the allowed address.
    """
    if "--disable-auto" in args:
        return None
    addresses = list(option_values(args, "--author-email", r"-[dmrs]*A"))
    squash = any(SQUASH.fullmatch(arg) for arg in args) and not {"--merge", "-m", "--rebase", "-r"} & set(args)
    return None if squash and addresses and set(addresses) == {ALLOWED} else MERGE_REASON


def api_refusal(args: list[str]) -> str | None:
    """Judge the arguments of ``gh api``.

    Args:
        args: Every argument after ``gh``.

    Returns:
        Why it is refused, or None when GitHub writes no commit for it.
    """
    endpoint = (positionals(args, GH_API_VALUE_FLAGS) + ["", ""])[1]
    if endpoint.endswith("graphql"):
        writes = any(GITHUB_COMMIT_MUTATIONS.search(arg) for arg in args if "query=" in arg)
        return GITHUB_COMMIT_REASON if writes else None
    methods = list(option_values(args, "--method", "-i?X"))
    reads = methods[-1].upper() in {"GET", "HEAD"} if methods else not any(a.startswith(GH_API_FIELDS) for a in args)
    return GITHUB_COMMIT_REASON if not reads and GITHUB_COMMIT_PATHS.search(endpoint) else None


def gh_refusal(args: list[str]) -> str | None:
    """Judge a GitHub CLI call.

    Args:
        args: Every argument after ``gh``.

    Returns:
        Why it is refused, or None when it is fine.
    """
    if "--help" in args or "-h" in args:
        return None
    if positionals(args, GH_VALUE_FLAGS)[:1] == ["api"]:
        return api_refusal(args)
    call = positionals(args, GH_VALUE_FLAGS)[:2]
    if call == ["pr", "merge"]:
        return merge_refusal(args)
    return GITHUB_COMMIT_REASON if call in (["pr", "update-branch"], ["pr", "revert"]) else None


def config_refusal(args: list[str]) -> str | None:
    """Judge the arguments of ``git config``.

    Args:
        args: Arguments after ``config``.

    Returns:
        Why it is refused, or None unless it changes a commit address to another one.
    """
    index = next((i for i, arg in enumerate(args) if arg.lower() in IDENTITY_KEYS), None)
    if index is None or CONFIG_READS & set(args[:index]):
        return None
    if CONFIG_UNSETS & set(args[:index]):
        return IDENTITY_REASON
    values = [arg for arg in args[index + 1 :] if not arg.startswith("-")]
    return IDENTITY_REASON if values and values[0] != ALLOWED else None


def uses_other_identity(directory: str, config: list[str], env: dict[str, str]) -> bool:
    """Ask git which addresses a commit would get.

    Args:
        directory: Directory the git command runs in.
        config: ``-c`` arguments of the command that affect the address.
        env: Variables the command sets that affect the address.

    Returns:
        True when git would use another author or committer address. False when
        git cannot tell, because then it cannot commit there either.
    """
    for role in ("GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT"):
        ident = subprocess.run(
            ["git", "-C", directory, *config, "var", role],
            capture_output=True,
            text=True,
            env={**os.environ, **env},
        )
        if ident.returncode == 0 and f"<{ALLOWED}>" not in ident.stdout:
            return True
    return False


def git_refusal(args: list[str], env: dict[str, str], cwd: str, depth: int) -> str | None:
    """Judge a git call.

    Args:
        args: Every argument after ``git``.
        env: Variables the command sets that affect the address.
        cwd: The session's working directory.
        depth: Nesting level of shell scripts and command substitutions.

    Returns:
        Why it is refused, or None when it keeps the allowed address.
    """
    config: list[str] = []
    index = 0
    while index < len(args) and args[index].startswith("-"):
        flag, equals, value = args[index].partition("=")
        if flag in GIT_VALUE_FLAGS and not equals:
            index += 1
            value = args[index] if index < len(args) else ""
        index += 1
        key, _, setting = value.partition("=")
        if flag == "-C":
            cwd = os.path.join(cwd, value)
        if flag in {"-c", "--config-env"} and key.lower() in IDENTITY_KEYS:
            if flag == "--config-env" or setting != ALLOWED:
                return IDENTITY_REASON
        if flag == "-c" and key.lower().startswith(FORWARDED_CONFIG):
            config += ["-c", value]
    subcommand, rest = (args[index], args[index + 1 :]) if index < len(args) else ("", [])
    if subcommand == "config":
        return config_refusal(rest)
    if subcommand == "filter-branch":
        return text_refusal(" ".join(rest))
    if subcommand == "commit":
        authors = option_values(rest, "--author", r"(?!)")
        if any(not author.strip().endswith(f"<{ALLOWED}>") for author in authors):
            return IDENTITY_REASON
    if subcommand == "rebase":
        for script in option_values(rest, "--exec", "-[ir]*x"):
            reason = refusal(script, cwd, depth + 1)
            if reason:
                return reason
    if subcommand in COMMITTING and uses_other_identity(cwd, config, env):
        return IDENTITY_REASON
    return None


def text_refusal(text: str) -> str | None:
    """Judge text that cannot be split into commands, such as a Python script.

    Args:
        text: The text to search.

    Returns:
        Why it is refused, or None when it spells out nothing the guard refuses.
    """
    for match in EMBEDDED_PR.finditer(text):
        reason = gh_refusal(["pr", match[1], *EMBEDDED_WORD.findall(match[2])])
        if reason:
            return reason
    if any(address != ALLOWED for address in EMBEDDED_IDENTITY.findall(text)):
        return IDENTITY_REASON
    return None


def segment_refusal(raw: list[str], cwd: str, depth: int) -> str | None:
    """Judge one simple command.

    Args:
        raw: The words of the simple command.
        cwd: The session's working directory.
        depth: Nesting level of shell scripts and command substitutions.

    Returns:
        Why it is refused, or None when it is fine.
    """
    words = unwrap(raw)
    head = os.path.basename(words[0]) if words else ""
    if head in NON_EXECUTING:
        return None
    assignments = [word for word in raw if ASSIGNMENT.match(word)]
    for word in assignments:
        if (IDENTITY_ENV.match(word) and word.split("=", 1)[1] != ALLOWED) or CONFIG_ENV.match(word):
            return IDENTITY_REASON
    if INTERPRETER.fullmatch(head):
        return text_refusal(" ".join(words))
    if head in HTTP_CLIENTS and any("api.github.com" in word for word in words) and not reads_hosts(words):
        writes = any(GITHUB_COMMIT_PATHS.search(word) or GITHUB_COMMIT_MUTATIONS.search(word) for word in words)
        return GITHUB_COMMIT_REASON if writes else None
    env = dict(word.split("=", 1) for word in assignments if FORWARDED_ENV.match(word))
    for index, word in enumerate(words):
        name = os.path.basename(word)
        if name == "gh":
            return gh_refusal(words[index + 1 :])
        if name == "git":
            return git_refusal(words[index + 1 :], env, cwd, depth)
        if name in SHELLS or name == "eval":
            script = shell_script(words[index:])
            return refusal(script, cwd, depth + 1) if script else None
    return None


def refusal(command: str, cwd: str, depth: int = 0) -> str | None:
    """Decide whether a shell command could put another address on a commit.

    Args:
        command: The shell command about to run.
        cwd: The session's working directory.
        depth: Nesting level of shell scripts and command substitutions.

    Returns:
        Why it is refused, with the command to use instead, or None to allow it.
    """
    text = strip_comments(drop_inert_heredocs(command).replace("\\\n", ""))
    tokens = tokenize(text)
    if tokens is None or depth > 5:
        return text_refusal(text)
    for nested in substitutions(text):
        reason = refusal(nested, cwd, depth + 1)
        if reason:
            return reason
    for raw, _ in segments(tokens):
        words = unwrap(raw)
        reason = segment_refusal(raw, cwd, depth) or (text_refusal(text) if words and reads_stdin(words) else None)
        if reason:
            return reason
    return None
