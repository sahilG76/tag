"""Claude Code PreToolUse hook that keeps agents from changing Railway on their own.

Inspects Bash commands that mention ``railway`` as a word that could run the
Railway CLI. Hostnames of deployed services (``*.railway.app``,
``*.railway.internal``), ``.railway/`` directories and file names such as
``railway.ts`` are not mentions. A command runs freely only when every mention is a parsed read-only ``railway`` call, an argument of a
command that never executes its arguments, or message text. Anything else is a
write: workers (sessions whose
``$CLAUDE_PROJECT_DIR`` is not the main checkout) are denied and told to ask the
orchestrator, and the orchestrator (the main checkout) gets a permission prompt
so Sahil decides. A command the hook cannot parse counts as a write, and any
failure inside the hook stops the command the same way.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import subprocess
import sys

ALWAYS_READ = {"logs", "status", "list", "whoami", "help", "link"}
LIST_ONLY = {
    "deployment": {"list", "ls"},
    "deployments": {"list", "ls"},
    "environment": {"list", "ls"},
    "environments": {"list", "ls"},
    "env": {"list", "ls"},
    "config": {"plan"},
}
HELP_FLAGS = {"-h", "--help", "-V", "--version"}
EXEC_SUBCOMMANDS = {"run", "ssh", "shell"}
VALUE_FLAGS = {"-s", "--service", "-e", "--environment", "-p", "--project"}
BOOLEAN_FLAGS = {"--json", "-k", "--kv", "-y", "--yes", "-v", "--verbose"}
SHELLS = {"sh", "bash", "zsh", "dash", "ksh", "fish"}
INTERPRETER = re.compile(r"(python|python3(\.\d+)?|node|perl|ruby)")
PREFIX_COMMANDS = {"sudo", "command", "exec", "nohup", "time", "nice", "builtin", "noglob"}
PACKAGE_RUNNERS = {"npx", "pnpx", "bunx"}
PACKAGE_MANAGERS = {"npm", "pnpm", "yarn", "bun"}
PACKAGE_EXEC = {"exec", "dlx", "x"}
NON_EXECUTING = {
    "echo",
    "printf",
    "grep",
    "egrep",
    "fgrep",
    "rg",
    "ag",
    "which",
    "whereis",
    "type",
    "man",
    "ls",
    "cat",
    "head",
    "tail",
    "less",
    "wc",
    "cd",
}
GIT_MESSAGE_FLAGS = {"-m", "--message", "-F", "--file"}
GIT_MESSAGE_CLUSTER = re.compile(r"-[a-zA-Z]+[mF]")
GH_MESSAGE_ACTIONS = {"create", "comment", "edit"}
GH_MESSAGE_FLAGS = {"--body", "-b", "--body-file", "-F", "--title", "-t"}
ORCA_MESSAGE_ACTIONS = {"send", "reply", "ask"}
ORCA_MESSAGE_FLAGS = {"--body", "--body-file", "--subject", "--question", "--files-modified", "--report-path"}
ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
SUBSTITUTION = re.compile(r"\$\(([^()]*)\)|`([^`]*)`")
SEPARATOR_CHARS = set(";&|()")
HEREDOC = re.compile(r"(?<!<)<<(?!<)(-?)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")
COMMAND_START = re.compile(r"[;&|(`]")
SERVICE_HOST = re.compile(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.railway\.(?:app|internal)(?![\w.-])")
NOT_COMMANDS = re.compile(r"\.railway/|(?<![\w.-])railway(?:\.(?!(?:app|com|internal)(?![\w-]))[A-Za-z0-9]+)+(?![\w-])")

DENY_REASON = (
    "Blocked: workers never change Railway. `{command}` is a Railway write. Ask the "
    "orchestrator with `orca orchestration ask` and end your turn; it runs Railway changes "
    "after Sahil approves (docs/factory.md, Worker steps). Only plain read-only calls run "
    "freely: logs, status, list, whoami, link, config plan, deployment list, environment list "
    "and --help. Listing variables counts as a write because it prints secret values."
)
ASK_REASON = (
    "Railway write: `{command}`. Volume and service ids are shared across environments, so "
    "check which environment this changes before approving."
)
UNCHECKED_REASON = (
    "The Railway guard hook could not check this command ({error}), so it is stopped. "
    "Workers: ask the orchestrator with `orca orchestration ask`."
)


def is_railway(token: str) -> bool:
    """Tell whether a command word names the Railway CLI.

    Args:
        token: A command word, possibly an absolute path or an npm package spec.

    Returns:
        True for ``railway`` at any path and for the ``@railway/cli`` package.
    """
    return os.path.basename(token) == "railway" or token.startswith("@railway/cli")


def drop_inert_heredocs(command: str) -> str:
    """Remove heredoc bodies fed to commands that never execute their input.

    Args:
        command: The shell command about to run.

    Returns:
        The command without bodies of heredocs fed to a command on the
        non-executing list, such as ``cat``, or to a message command such as
        ``git commit -F -``. Bodies fed to shells or any other command stay, so
        they are still inspected.
    """
    lines = command.split("\n")
    kept: list[str] = []
    index = 0
    while index < len(lines):
        line = lines[index]
        kept.append(line)
        index += 1
        match = HEREDOC.search(line)
        if not match:
            continue
        words = [word.strip("\"'") for word in COMMAND_START.split(line[: match.start()])[-1].split()]
        if not words or (os.path.basename(words[0]) not in NON_EXECUTING and message_values(words) is None):
            continue
        strip_tabs, delimiter = match.group(1), match.group(3)
        while index < len(lines):
            body = lines[index].lstrip("\t") if strip_tabs else lines[index]
            index += 1
            if body.strip() == delimiter or body.startswith(delimiter + ")"):
                kept.append(body[len(delimiter) :])
                break
    return "\n".join(kept)


def strip_comments(command: str) -> str:
    """Remove shell comments: a ``#`` that starts a word outside quotes, to the end of its line.

    Args:
        command: The shell command about to run.

    Returns:
        The command without comments, or unchanged when its quotes do not
        balance, so the tokenizer rejects it.
    """
    kept: list[str] = []
    quote = ""
    index = 0
    while index < len(command):
        char = command[index]
        if quote == "'":
            quote = "" if char == "'" else quote
        elif char == "\\" and index + 1 < len(command):
            kept.append(char)
            index += 1
            char = command[index]
        elif quote == '"':
            quote = "" if char == '"' else quote
        elif char in "'\"":
            quote = char
        elif char == "#" and (not kept or kept[-1].isspace() or kept[-1] in SEPARATOR_CHARS):
            end = command.find("\n", index)
            index = len(command) if end == -1 else end
            continue
        kept.append(char)
        index += 1
    return command if quote else "".join(kept)


def tokenize(command: str) -> list[str] | None:
    """Split a shell command into words and operators.

    Args:
        command: The shell command about to run.

    Returns:
        The tokens, or None when the command cannot be parsed.
    """
    lexer = shlex.shlex(command.replace("\n", " ; "), posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    lexer.commenters = ""
    try:
        return list(lexer)
    except ValueError:
        return None


def skip_flags(words: list[str]) -> list[str]:
    """Drop leading flags and ``--``.

    Args:
        words: Words that may start with flags.

    Returns:
        The words from the first non-flag on.
    """
    index = 0
    while index < len(words) and words[index].startswith("-"):
        index += 1
    return words[index:]


def unwrap(words: list[str]) -> list[str]:
    """Strip environment assignments and wrappers that run the command after them.

    Args:
        words: One simple command.

    Returns:
        The words starting at the command that actually runs.
    """
    while words:
        head = os.path.basename(words[0])
        if ASSIGNMENT.match(words[0]):
            words = words[1:]
        elif head == "command" and len(words) > 1 and words[1] in {"-v", "-V"}:
            return words
        elif head == "env" or head in PREFIX_COMMANDS or head in PACKAGE_RUNNERS:
            words = skip_flags(words[1:])
        elif head in PACKAGE_MANAGERS and len(words) > 1 and words[1] in PACKAGE_EXEC:
            words = skip_flags(words[2:])
        else:
            return words
    return words


def shell_script(words: list[str]) -> str | None:
    """Return the script a shell or ``eval`` is asked to run.

    Args:
        words: An unwrapped simple command.

    Returns:
        The ``-c`` script or the ``eval`` arguments, or None for other commands.
    """
    head = os.path.basename(words[0])
    if head == "eval":
        return " ".join(words[1:])
    if head in SHELLS:
        for index, word in enumerate(words[1:-1], start=1):
            if re.fullmatch(r"-[a-z]*c[a-z]*", word):
                return words[index + 1]
    return None


def reads_stdin(words: list[str]) -> bool:
    """Tell whether a command is a shell or interpreter running a script from standard input.

    Args:
        words: An unwrapped simple command.

    Returns:
        True for a bare ``eval``, a shell with no ``-c`` and no script file, or
        an interpreter given no arguments or ``-``.
    """
    head = os.path.basename(words[0])
    args = words[1:]
    if head == "eval":
        return not args
    if head in SHELLS:
        return all(arg.startswith("-") and not re.fullmatch(r"-[a-z]*c[a-z]*", arg) for arg in args)
    if INTERPRETER.fullmatch(head):
        return not args or "-" in args
    return False


def help_only(args: list[str]) -> bool:
    """Tell whether a Railway command line only asks for help or the version.

    Args:
        args: Arguments after ``railway``.

    Returns:
        True when the first flag is a help or version flag and only plain words
        come before it, unless the subcommand runs other programs.
    """
    for index, arg in enumerate(args):
        if arg.startswith("-"):
            return arg in HELP_FLAGS and (index == 0 or args[0] not in EXEC_SUBCOMMANDS)
    return False


def positionals(args: list[str]) -> list[str] | None:
    """List the positional arguments of a Railway command line.

    Args:
        args: Arguments after ``railway``.

    Returns:
        The positionals with known flags and their values removed, or None when
        an unknown flag appears before the subcommand.
    """
    result: list[str] = []
    skip_next = False
    for arg in args:
        if skip_next:
            skip_next = False
        elif arg in VALUE_FLAGS:
            skip_next = True
        elif arg.startswith("-"):
            if not result and arg.split("=")[0] not in VALUE_FLAGS | BOOLEAN_FLAGS:
                return None
        else:
            result.append(arg)
    return result


def railway_writes(args: list[str]) -> bool:
    """Tell whether a Railway CLI invocation can change anything.

    Args:
        args: Arguments after ``railway``.

    Returns:
        False only for commands on the read-only list.
    """
    if not args or help_only(args):
        return False
    words = positionals(args)
    if not words:
        return True
    subcommand, rest = words[0], words[1:]
    if subcommand in ALWAYS_READ:
        return False
    if subcommand in LIST_ONLY:
        return not rest or rest[0] not in LIST_ONLY[subcommand]
    return True


def segments(tokens: list[str]) -> list[tuple[list[str], list[str]]]:
    """Split tokens into simple commands, setting redirection targets aside.

    Args:
        tokens: Output of :func:`tokenize`.

    Returns:
        One ``(words, redirection targets)`` pair per simple command between
        ``;``, ``&&``, ``||``, ``|``, ``&`` and parentheses. Process
        substitutions such as ``<(`` split commands like parentheses do.
    """
    result: list[tuple[list[str], list[str]]] = [([], [])]
    target_next = False
    for token in tokens:
        if target_next:
            target_next = False
            result[-1][1].append(token)
            continue
        is_operator = bool(token) and set(token) <= SEPARATOR_CHARS | {"<", ">"}
        if is_operator and ("(" in token or ")" in token or not ("<" in token or ">" in token)):
            result.append(([], []))
        elif is_operator:
            words = result[-1][0]
            if words and words[-1].isdigit():
                words.pop()
            target_next = True
        else:
            result[-1][0].append(token)
    return [(words, targets) for words, targets in result if words or targets]


def flag_values(args: list[str], flags: set[str], cluster: re.Pattern[str] | None = None) -> list[str]:
    """Collect the values given to message flags.

    Args:
        args: Command arguments.
        flags: Flags that take a message or a message file as their value.
        cluster: Pattern for short flag clusters that end in a message flag, such
            as ``-am``.

    Returns:
        Every value passed as ``--flag value``, ``--flag=value`` or a cluster.
    """
    values: list[str] = []
    for index, arg in enumerate(args):
        name = arg.split("=", 1)[0]
        if name in flags and "=" in arg:
            values.append(arg)
        elif (arg in flags or (cluster and cluster.fullmatch(arg))) and index + 1 < len(args):
            values.append(args[index + 1])
    return values


def message_values(words: list[str]) -> list[str] | None:
    """Return the message text of a command that only records a message.

    Args:
        words: An unwrapped simple command.

    Returns:
        The message values of ``git commit``, ``gh pr|issue create|comment|edit``
        and ``orca orchestration send|reply|ask``, or None for any other command.
    """
    head = os.path.basename(words[0])
    if head == "git":
        index = 1
        while index < len(words) and words[index].startswith("-"):
            index += 2 if words[index] in {"-C", "-c"} else 1
        if index < len(words) and words[index] == "commit":
            return flag_values(words[index + 1 :], GIT_MESSAGE_FLAGS, GIT_MESSAGE_CLUSTER)
    if head == "gh" and len(words) > 2 and words[1] in {"pr", "issue"} and words[2] in GH_MESSAGE_ACTIONS:
        return flag_values(words[3:], GH_MESSAGE_FLAGS)
    if head == "orca" and len(words) > 2 and words[1] == "orchestration" and words[2] in ORCA_MESSAGE_ACTIONS:
        return flag_values(words[3:], ORCA_MESSAGE_FLAGS)
    return None


def command_text(token: str) -> str:
    """Remove the parts of a word where ``railway`` can never be a command.

    Args:
        token: A word or a whole script.

    Returns:
        The text without service hostnames such as ``api.up.railway.app`` or
        ``postgres.railway.internal``, ``.railway/`` directories and file names
        such as ``railway.ts``. Hosts of Railway's own API, such as
        ``backboard.railway.app``, stay.
    """
    without_hosts = SERVICE_HOST.sub(lambda match: match[0] if "backboard" in match[0] else "", token)
    return NOT_COMMANDS.sub("", without_hosts)


def mentions(tokens: list[str]) -> int:
    """Count the mentions of ``railway`` that could run the Railway CLI.

    Args:
        tokens: Words of a command.

    Returns:
        How many times ``railway`` appears across them outside the parts
        :func:`command_text` removes.
    """
    return sum(command_text(token).count("railway") for token in tokens)


def classify(command: str, depth: int = 0) -> str:
    """Classify a shell command by the Railway calls it makes.

    Every mention of ``railway`` must be accounted for: as part of a parsed
    read-only ``railway`` call, as an argument of a command that never executes
    its arguments, as message text of a commit, PR or orchestration message, or
    as a redirection target. Any mention left over makes the command a write.

    Args:
        command: The shell command about to run.
        depth: Nesting level of shell scripts and command substitutions.

    Returns:
        ``"none"`` when it never runs Railway, ``"read"`` when every Railway call
        is a parsed read-only call, ``"write"`` otherwise.
    """
    if not mentions([command]):
        return "none"
    text = strip_comments(drop_inert_heredocs(command).replace("\\\n", ""))
    tokens = tokenize(text)
    if tokens is None or depth > 5:
        return "write"
    for a, b in SUBSTITUTION.findall(text):
        nested = a or b
        if mentions([nested]) and classify(nested, depth + 1) != "read":
            return "write"
    found = "none"
    accounted = 0
    for raw, targets in segments(tokens):
        accounted += mentions(targets)
        words = unwrap(raw)
        if not words:
            continue
        if reads_stdin(words):
            return "write"
        head = os.path.basename(words[0])
        script = shell_script(words)
        messages = message_values(words)
        if script is not None:
            result = classify(script, depth + 1)
            if result == "write":
                return "write"
            if result == "read":
                found = "read"
            accounted += mentions([script])
        elif is_railway(words[0]):
            if railway_writes(words[1:]):
                return "write"
            found = "read"
            accounted += mentions(raw)
        elif head in NON_EXECUTING:
            accounted += mentions(raw)
        elif messages is not None:
            accounted += mentions(messages)
    return "write" if accounted < mentions(tokens) else found


def git(cwd: str, *args: str) -> str:
    """Run a git command and return its trimmed standard output.

    Args:
        cwd: Directory to run git in.
        *args: Arguments passed to git.

    Returns:
        The command's standard output without surrounding whitespace, empty on failure.
    """
    result = subprocess.run(["git", "-C", cwd, *args], capture_output=True, text=True)
    return result.stdout.strip() if result.returncode == 0 else ""


def in_main_checkout(cwd: str) -> bool:
    """Tell whether a directory is inside the repository's main checkout.

    Args:
        cwd: The session's working directory.

    Returns:
        True when the directory's worktree is the one that owns the shared git
        directory, False for linked worktrees and anything git cannot resolve.
    """
    common = git(cwd, "rev-parse", "--path-format=absolute", "--git-common-dir")
    top = git(cwd, "rev-parse", "--show-toplevel")
    if not common or not top or os.path.basename(common) != ".git":
        return False
    return os.path.realpath(os.path.dirname(common)) == os.path.realpath(top)


def verdict(orchestrator: bool, reason: str) -> dict:
    """Build the PreToolUse output that stops a command.

    Args:
        orchestrator: Whether the session runs in the main checkout.
        reason: Why the command is stopped.

    Returns:
        ``ask`` for the orchestrator, ``deny`` for anyone else.
    """
    return {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "ask" if orchestrator else "deny",
            "permissionDecisionReason": reason,
        }
    }


def orchestrator_session() -> bool:
    """Tell whether this Claude session belongs to the orchestrator.

    Returns:
        True when ``$CLAUDE_PROJECT_DIR`` is the main checkout. A missing
        variable or any git failure counts as a worker.
    """
    project = os.environ.get("CLAUDE_PROJECT_DIR")
    try:
        return bool(project) and in_main_checkout(project)
    except Exception:
        return False


def decide(command: str) -> dict | None:
    """Build the hook's permission decision for a command.

    Args:
        command: The shell command about to run.

    Returns:
        The PreToolUse output with ``ask`` or ``deny``, or None to let the
        command through untouched.
    """
    if classify(command) != "write":
        return None
    orchestrator = orchestrator_session()
    reason = (ASK_REASON if orchestrator else DENY_REASON).format(command=command)
    return verdict(orchestrator, reason)


def main() -> int:
    """Read the hook payload from stdin and print a decision for Railway writes.

    Any failure to read the payload or classify the command stops the command
    instead of letting it through.

    Returns:
        Always 0; the decision travels as JSON on stdout.
    """
    try:
        command = json.load(sys.stdin)["tool_input"]["command"]
        if not isinstance(command, str):
            raise TypeError("tool_input.command is not a string")
        decision = decide(command)
    except Exception as error:
        decision = verdict(orchestrator_session(), UNCHECKED_REASON.format(error=error))
    if decision is not None:
        print(json.dumps(decision))
    return 0


if __name__ == "__main__":
    sys.exit(main())
