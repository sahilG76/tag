"""Claude Code PreToolUse hook that keeps agents from changing Railway on their own.

Inspects Bash commands that mention ``railway``. A command runs freely only
when every mention is a parsed read-only ``railway`` call, an argument of a
command that never executes its arguments, message text, or the hostname of a
deployed service (``*.railway.app``, ``*.railway.internal``) handed to a plain
GET or HEAD request, ``open`` or a repo script. Everything else is stopped.

Workers (sessions whose ``$CLAUDE_PROJECT_DIR`` is not the main checkout) are
denied and told to ask the orchestrator. In the orchestrator (the main
checkout) a recognized write gets a permission prompt so Sahil decides, and a
command the hook cannot confirm as read-only is denied with what tripped it and
how to rewrite it, so a read never waits on Sahil. A plain ``railway`` call that
is not a known read always counts as a write, so every change can be approved.

Listing variables is refused in every inline form, because anything around it can
make it print values. The orchestrator may run ``scripts/railway-names`` instead,
which prints only the names, and only as the whole command, by its absolute path
in the main checkout. Edits to that script need the same review as this hook.

A failure inside the hook stops the command: denied in workers, a prompt in the
orchestrator.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import subprocess
import sys
from typing import NamedTuple

ALWAYS_READ = {"logs", "status", "list", "whoami", "help", "link"}
LIST_ONLY = {
    "deployment": {"list", "ls"},
    "deployments": {"list", "ls"},
    "environment": {"list", "ls"},
    "environments": {"list", "ls"},
    "env": {"list", "ls"},
    "config": {"plan"},
}
READ_ACTIONS = {"list", "ls", "status", "logs", "config", "show", "info", "describe", "search"}
UNLISTED_READS = {"ls", "metrics", "docs", "changelog"}
VARIABLES = {"variable", "variables", "vars", "var"}
STANDALONE_WRITES = {
    "add",
    "connect",
    "delete",
    "deploy",
    "down",
    "init",
    "redeploy",
    "restart",
    "rm",
    "run",
    "scale",
    "shell",
    "ssh",
    "unlink",
    "up",
}
GROUPS = VARIABLES | {
    "bucket",
    "config",
    "cron",
    "deployment",
    "deployments",
    "domain",
    "env",
    "environment",
    "environments",
    "project",
    "service",
    "volume",
    "volumes",
}
CHANGE_ACTIONS = STANDALONE_WRITES | {
    "apply",
    "attach",
    "create",
    "detach",
    "edit",
    "new",
    "remove",
    "rename",
    "set",
    "update",
}
HELP_FLAGS = {"-h", "--help", "-V", "--version"}
EXEC_SUBCOMMANDS = {"run", "ssh", "shell"}
VALUE_FLAGS = {"-s", "--service", "-e", "--environment", "-p", "--project"}
BOOLEAN_FLAGS = {"--json", "-k", "--kv", "-y", "--yes", "-v", "--verbose"}
SHELLS = {"sh", "bash", "zsh", "dash", "ksh", "fish"}
INTERPRETER = re.compile(r"(python|python3(\.\d+)?|node|perl|ruby)")
PREFIX_COMMANDS = {"sudo", "command", "exec", "nohup", "time", "nice", "builtin", "noglob"}
RESERVED_WORDS = {"do", "then", "else", "elif", "if", "while", "until", "!", "{"}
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
DATA_COMMANDS = NON_EXECUTING | {"curl", "wget", "[", "[[", "test", "case", "for", "sleep", "seq", "cut", "tr", "jq"}
GIT_MESSAGE_FLAGS = {"-m", "--message", "-F", "--file"}
GIT_MESSAGE_CLUSTER = re.compile(r"-[a-zA-Z]+[mF]")
GH_MESSAGE_ACTIONS = {"create", "comment", "edit"}
GH_MESSAGE_FLAGS = {"--body", "-b", "--body-file", "-F", "--title", "-t"}
GH_READ_ACTIONS = {"view", "list", "checks", "diff", "status"}
ORCA_MESSAGE_ACTIONS = {"send", "reply", "ask"}
ORCA_MESSAGE_FLAGS = {"--body", "--body-file", "--subject", "--question", "--files-modified", "--report-path"}
ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
EMBEDDED_CALL = re.compile(
    r"(?<![\w.-])railway(?:/cli)?(?:@[\w.]+)?(?:\.js)?(?=[\s\"'`,\[\]()])([^;|&\n]*)"
)
EMBEDDED_WORD = re.compile(r"[^\s\"'`,\[\]()]+")
SUBCOMMAND = re.compile(r"[A-Za-z][\w-]*")
NAMES_ARGUMENT = r"[A-Za-z0-9][A-Za-z0-9_-]*"
SEPARATOR_CHARS = set(";&|()")
HEREDOC = re.compile(r"(?<!<)<<(?!<)(-?)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")
COMMAND_START = re.compile(r"[;&|(`]")
SERVICE_HOST = re.compile(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.railway\.(?:app|internal)(?![\w.-])")
HOST_READERS = {"open"}
REPO_SCRIPT = re.compile(r"(\./)?scripts/[\w.-]+")
READ_METHODS = {"GET", "HEAD"}
CURL_SENDS = ("--data", "--form", "--upload-file", "--json", "--config", "--post", "--next")
CURL_SEND_SHORT = set("dFTK")
CURL_VALUE_SHORT = set("oHuAewmrbcxUEYyzCPQ")
WGET_SENDS = ("--post", "--body", "--execute")
HTTPIE_CLIENTS = {"http", "https", "xh", "xhs"}
HTTP_CLIENTS = HTTPIE_CLIENTS | {"curl", "wget"}
HTTPIE_SENDS = ("--form", "--multipart", "--raw", "-f")
HTTPIE_ITEM = re.compile(r"^[^:=@]*?(==|:=@|:=|=@|=|@|:)")

RANK = {"none": 0, "read": 1, "unclear": 2, "write": 3}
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
REFUSE_REASON = (
    "Blocked without asking Sahil: the Railway guard could not confirm that this command only "
    "reads. What tripped it: {detail}. Rewrite the command and carry on. Reads run freely as "
    "plain calls: logs, status, list, whoami, link, config plan, deployment list, environment "
    "list and --help. For files and text, use the Read tool, `cat` or `grep`. To list variable "
    "names, run `{script} <service> <environment>` as the whole command. To change Railway, run "
    "the change as its own plain `railway ...` command, which asks Sahil to approve it."
)
UNCHECKED_REASON = (
    "The Railway guard hook could not check this command ({error}), so it is stopped. "
    "Workers: ask the orchestrator with `orca orchestration ask`."
)


class Finding(NamedTuple):
    """What the guard concluded about a command or a part of it.

    Attributes:
        kind: ``"none"`` when it never runs Railway, ``"read"`` when every
            Railway call is a parsed read-only call, ``"unclear"``
            when it cannot be confirmed as read-only, ``"write"`` when it holds a
            recognized write.
        detail: What tripped the guard, for ``"unclear"``.
    """

    kind: str
    detail: str = ""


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
        they are still inspected. The shell runs substitutions in a body whose
        delimiter is not quoted, so those that mention ``railway`` stay, each as
        a command on its own line. A body whose end line is not found stays whole.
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
        strip_tabs, quoted, delimiter = match.groups()
        body: list[str] = []
        rest: list[str] = []
        while index < len(lines):
            text = lines[index].lstrip("\t") if strip_tabs else lines[index]
            index += 1
            if text.strip() == delimiter or text.startswith(delimiter + ")"):
                rest.append(text[len(delimiter) :])
                break
            body.append(text)
        if not rest:
            kept += body
        elif not quoted:
            kept += [run for run in substitutions("\n".join(body), quoting=False) if "railway" in run]
        kept += rest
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
    """Strip assignments, shell keywords and wrappers that run the command after them.

    Args:
        words: One simple command.

    Returns:
        The words starting at the command that actually runs.
    """
    while words:
        head = os.path.basename(words[0])
        if ASSIGNMENT.match(words[0]) or words[0] in RESERVED_WORDS:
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


def railway_call(args: list[str]) -> Finding:
    """Judge a Railway CLI invocation by its arguments.

    Args:
        args: Arguments after ``railway``.

    Returns:
        ``read`` for the free read-only list, ``unclear`` for known reads outside
        it, for listing variables and for a subcommand that is not a literal word,
        and ``write`` for every other subcommand, known or not.
    """
    if not args or help_only(args):
        return Finding("read")
    words = positionals(args)
    if not words:
        if any(arg in CHANGE_ACTIONS for arg in args):
            return Finding("write")
        return Finding("unclear", "a `railway` call with flags the guard does not know before the subcommand")
    subcommand, rest = words[0], words[1:]
    if subcommand in ALWAYS_READ or (rest and rest[0] in LIST_ONLY.get(subcommand, ())):
        return Finding("read")
    if not SUBCOMMAND.fullmatch(subcommand):
        return Finding("unclear", f"`railway {subcommand}`, whose subcommand is not written out")
    if subcommand in VARIABLES:
        if any(arg.startswith(("--set", "--remove")) for arg in args) or (rest and rest[0] not in {"list", "ls"}):
            return Finding("write")
        return Finding("unclear", f"`railway {subcommand}` can print secret values, whatever it is piped into")
    if subcommand in UNLISTED_READS or (
        subcommand not in STANDALONE_WRITES and rest and rest[0] in READ_ACTIONS
    ):
        return Finding("unclear", f"`railway {' '.join(words[:2])}` is not on the guard's list of free reads")
    return Finding("write")


def embedded_write(text: str) -> bool:
    """Tell whether text the guard cannot parse spells out a Railway write.

    Args:
        text: Shell text, or the words of a command that may run its arguments.

    Returns:
        True when ``railway`` is followed by a known write, such as
        ``railway up`` or ``['railway', 'volume', 'delete']``.
    """
    for match in EMBEDDED_CALL.finditer(text):
        args = EMBEDDED_WORD.findall(match[1])
        words = positionals(args) or []
        if not words or railway_call(args).kind != "write":
            continue
        if words[0] in STANDALONE_WRITES:
            return True
        if words[0] in GROUPS and any(
            arg in CHANGE_ACTIONS or arg.startswith(("--set", "--remove")) for arg in args
        ):
            return True
    return False


def unconfirmed(text: str, detail: str) -> Finding:
    """Judge text that cannot be confirmed as read-only.

    Args:
        text: The text to search for a recognized write.
        detail: What tripped the guard.

    Returns:
        ``write`` when the text spells out a Railway write, else ``unclear``.
    """
    return Finding("write") if embedded_write(text) else Finding("unclear", detail)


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


def substitution_end(text: str, start: int) -> int:
    """Find the parenthesis that closes a command substitution.

    Args:
        text: Shell text.
        start: Index right after the opening ``$(``.

    Returns:
        The index of the closing parenthesis, or the end of the text when the
        substitution never closes. Quoted parentheses do not count.
    """
    depth = 1
    quote = ""
    index = start
    while index < len(text):
        char = text[index]
        if quote == "'":
            quote = "" if char == "'" else quote
        elif char == "\\":
            index += 1
        elif text.startswith("$(", index):
            index = substitution_end(text, index + 2)
        elif quote == '"':
            quote = "" if char == '"' else quote
        elif char in "'\"":
            quote = char
        elif char in "()":
            depth += 1 if char == "(" else -1
            if depth == 0:
                return index
        index += 1
    return len(text)


def substitutions(text: str, quoting: bool = True) -> list[str]:
    """List the outermost command substitutions the shell would run.

    Args:
        text: Shell text without comments.
        quoting: Whether quotes have their usual meaning. In a heredoc body they
            are plain characters.

    Returns:
        The commands inside ``$(...)`` and backticks, except in single quotes,
        where the shell does not run them.
    """
    result: list[str] = []
    quote = ""
    index = 0
    while index < len(text):
        char = text[index]
        if quote == "'":
            quote = "" if char == "'" else quote
        elif char == "\\":
            index += 1
        elif text.startswith("$(", index):
            end = substitution_end(text, index + 2)
            result.append(text[index + 2 : end])
            index = end
        elif char == "`":
            end = text.find("`", index + 1)
            end = len(text) if end == -1 else end
            result.append(text[index + 1 : end])
            index = end
        elif quoting and char in "'\"" and quote in {"", char}:
            quote = "" if quote else char
        index += 1
    return result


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


def gh_reads(words: list[str]) -> bool:
    """Tell whether a command only reads a GitHub PR or issue.

    Args:
        words: An unwrapped simple command.

    Returns:
        True for ``gh pr|issue view|list|checks|diff|status``, whose arguments,
        such as a ``--jq`` filter, are never executed.
    """
    return words[0] == "gh" and len(words) > 2 and words[1] in {"pr", "issue"} and words[2] in GH_READ_ACTIONS


def mentions(tokens: list[str]) -> int:
    """Count the mentions of ``railway`` in tokens.

    Args:
        tokens: Words of a command.

    Returns:
        How many times ``railway`` appears across them.
    """
    return sum(token.count("railway") for token in tokens)


def host_mentions(words: list[str]) -> int:
    """Count the mentions of ``railway`` inside hostnames of deployed services.

    Args:
        words: Words of a command.

    Returns:
        How many times ``railway`` appears in hosts such as
        ``api.up.railway.app`` or ``postgres.railway.internal``. Hosts of
        Railway's own API, such as ``backboard.railway.app``, are not counted.
    """
    return sum(
        match[0].count("railway")
        for word in words
        for match in SERVICE_HOST.finditer(word)
        if "backboard" not in match[0]
    )


def method_reads(method: str) -> bool:
    return method.upper() in READ_METHODS


def curl_reads(args: list[str]) -> bool:
    """Tell whether curl arguments make only GET or HEAD requests.

    Args:
        args: Arguments after ``curl``.

    Returns:
        False when a request method other than GET or HEAD is set, or when
        data, a form, an upload or a config file is sent.
    """
    for index, arg in enumerate(args):
        following = args[index + 1] if index + 1 < len(args) else ""
        if arg.startswith("--"):
            name, _, value = arg.partition("=")
            if name.startswith(CURL_SENDS) or (name == "--request" and not method_reads(value or following)):
                return False
        elif arg.startswith("-"):
            for position, char in enumerate(arg[1:], start=2):
                if char in CURL_SEND_SHORT:
                    return False
                if char == "X":
                    if not method_reads(arg[position:] or following):
                        return False
                    break
                if char in CURL_VALUE_SHORT:
                    break
    return True


def wget_reads(args: list[str]) -> bool:
    """Tell whether wget arguments make only GET or HEAD requests.

    Args:
        args: Arguments after ``wget``.

    Returns:
        False when a method other than GET or HEAD is set, when a body or
        post data is sent, or when commands are executed with ``-e``.
    """
    for index, arg in enumerate(args):
        following = args[index + 1] if index + 1 < len(args) else ""
        if arg.startswith("--"):
            name, _, value = arg.partition("=")
            if name.startswith(WGET_SENDS) or (name == "--method" and not method_reads(value or following)):
                return False
        elif arg.startswith("-") and "e" in arg:
            return False
    return True


def httpie_reads(args: list[str]) -> bool:
    """Tell whether HTTPie or xh arguments make only GET or HEAD requests.

    Args:
        args: Arguments after ``http``, ``https``, ``xh`` or ``xhs``.

    Returns:
        False when a method other than GET or HEAD is given, when a form or
        raw body is sent, or when any request item other than a header or a
        query parameter is given.
    """
    if any(arg.startswith(HTTPIE_SENDS) for arg in args):
        return False
    words = [arg for arg in args if not arg.startswith("-")]
    if words and re.fullmatch(r"[A-Za-z]+", words[0]):
        if not method_reads(words[0]):
            return False
        words = words[1:]
    for item in words[1:]:
        match = HTTPIE_ITEM.match(item)
        if not match or match[1] not in {"==", ":"}:
            return False
    return True


def reads_hosts(words: list[str]) -> bool:
    """Tell whether a command only reads from the service hosts it names.

    Args:
        words: An unwrapped simple command.

    Returns:
        True for ``curl``, ``wget``, HTTPie and xh making only GET or HEAD
        requests, for ``open`` and for scripts in the repo's ``scripts/``.
    """
    head = os.path.basename(words[0])
    if head == "curl":
        return curl_reads(words[1:])
    if head == "wget":
        return wget_reads(words[1:])
    if head in HTTPIE_CLIENTS:
        return httpie_reads(words[1:])
    return head in HOST_READERS or bool(REPO_SCRIPT.fullmatch(words[0]))


def output_is_data(parts: list[tuple[list[str], list[str]]]) -> bool:
    """Tell whether a command only handles expanded text as data.

    Args:
        parts: Output of :func:`segments` for the whole command.

    Returns:
        True when every command given a variable or a substitution is known not
        to execute its arguments. A bare assignment runs nothing.
    """
    for raw, _ in parts:
        words = unwrap(raw)
        expanded = any("$" in word or "`" in word for word in words)
        if expanded and os.path.basename(words[0]) not in DATA_COMMANDS:
            return False
    return True


def classify_segment(raw: list[str], depth: int) -> Finding:
    """Judge one simple command.

    Args:
        raw: The words of the simple command.
        depth: Nesting level of shell scripts and command substitutions.

    Returns:
        The finding for this command. A mention of ``railway`` that is not
        accounted for makes it ``unclear``, or ``write`` when its words spell out
        a recognized write.
    """
    words = unwrap(raw)
    found = Finding("none")
    accounted = 0
    if words:
        head = os.path.basename(words[0])
        script = shell_script(words)
        messages = message_values(words)
        if script is not None:
            found = classify(script, depth + 1)
            accounted = mentions([script])
        elif is_railway(words[0]):
            found = railway_call(words[1:])
            accounted = mentions(raw)
        elif head in NON_EXECUTING:
            accounted = mentions(raw)
        elif gh_reads(words):
            accounted = mentions(words)
        elif messages is not None:
            accounted = mentions(messages)
        elif reads_hosts(words):
            accounted = host_mentions(words)
        elif head in HTTP_CLIENTS and mentions(words):
            return Finding("write")
    if accounted < mentions(raw):
        name = words[0] if words else raw[0]
        detail = f"`railway` appears in the arguments of `{name}`, which the guard cannot rule out running"
        return max(found, unconfirmed(" ".join(raw), detail), key=lambda finding: RANK[finding.kind])
    return found


def classify(command: str, depth: int = 0) -> Finding:
    """Classify a shell command by the Railway calls it makes.

    Every mention of ``railway`` must be accounted for: as part of a parsed
    ``railway`` call, as an argument of a command that never executes its
    arguments, as message text of a commit, PR or orchestration message, as a
    service hostname read by :func:`reads_hosts`, or as a redirection target.
    The whole command is always inspected, so a recognized write outranks
    anything unclear next to it.

    Args:
        command: The shell command about to run.
        depth: Nesting level of shell scripts and command substitutions.

    Returns:
        The most serious finding in the command.
    """
    if "railway" not in command:
        return Finding("none")
    text = strip_comments(drop_inert_heredocs(command).replace("\\\n", ""))
    tokens = tokenize(text)
    if tokens is None:
        return unconfirmed(text, "its quotes do not balance, so it cannot be parsed")
    if depth > 5:
        return unconfirmed(text, "it nests too many shells or substitutions")
    parts = segments(tokens)
    findings = [Finding("none")]
    for nested in substitutions(text):
        if "railway" in nested:
            finding = classify(nested, depth + 1)
            only_hosts = host_mentions([nested]) == mentions([nested])
            if finding.kind == "none" and not (only_hosts and output_is_data(parts)):
                detail = f"the output of `$({nested})` could be run as a command; run it outside `$(...)`"
                finding = unconfirmed(text, detail)
            findings.append(finding)
    for raw, _ in parts:
        words = unwrap(raw)
        if words and reads_stdin(words):
            detail = f"`{words[0]}` runs a script from standard input next to a mention of `railway`"
            findings.append(unconfirmed(command, detail))
        findings.append(classify_segment(raw, depth))
    return max(findings, key=lambda finding: RANK[finding.kind])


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


def verdict(decision: str, reason: str) -> dict:
    """Build the PreToolUse output that stops a command.

    Args:
        decision: ``"ask"`` for a permission prompt or ``"deny"``.
        reason: Why the command is stopped.

    Returns:
        The hook output Claude Code expects.
    """
    return {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": decision,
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


def names_script() -> str:
    """Locate the script that lists variable names.

    Returns:
        The absolute path of ``scripts/railway-names`` in the session's checkout,
        quoted for the shell. An absolute path runs the reviewed script whatever
        the current directory is.

    Raises:
        RuntimeError: If git cannot resolve the checkout.
    """
    top = git(os.environ["CLAUDE_PROJECT_DIR"], "rev-parse", "--show-toplevel")
    if not top:
        raise RuntimeError("git could not locate the checkout")
    return shlex.quote(os.path.join(top, "scripts", "railway-names"))


def decide(command: str) -> dict | None:
    """Build the hook's permission decision for a command.

    Args:
        command: The shell command about to run.

    Returns:
        The PreToolUse output with ``ask`` or ``deny``, or None to let the
        command through untouched.
    """
    finding = classify(command)
    if finding.kind in {"none", "read"}:
        return None
    if not orchestrator_session():
        return verdict("deny", DENY_REASON.format(command=command))
    if finding.kind == "write":
        return verdict("ask", ASK_REASON.format(command=command))
    script = names_script()
    if re.fullmatch(f"{re.escape(script)} {NAMES_ARGUMENT} {NAMES_ARGUMENT}", command):
        return None
    return verdict("deny", REFUSE_REASON.format(detail=finding.detail, script=script))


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
        decision = verdict("ask" if orchestrator_session() else "deny", UNCHECKED_REASON.format(error=error))
    if decision is not None:
        print(json.dumps(decision))
    return 0


if __name__ == "__main__":
    sys.exit(main())
