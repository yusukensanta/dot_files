#!/usr/bin/env python3
"""Claude Code PreToolUse hook that guards pushes and pull request merges.

It reads the text of a Bash command, so it catches mistakes; it is not a
security boundary. Anything about a push it cannot work out is put to the user.
"""

# Must run on Python 3.9: a hook that fails to start lets every command through.
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import NamedTuple, TextIO

SHELLS = {"sh", "bash", "zsh", "dash"}
KEYWORDS = {"if", "then", "else", "elif", "fi", "while", "until", "do", "done", "!", "{", "}"}
WRAPPERS = {"env", "command", "builtin", "nohup", "time", "timeout", "sudo", "nice",
            "stdbuf", "setsid", "exec", "xargs", "coproc", "find"}
RISKY_PUSH_FLAGS = ("force", "force-with-lease", "delete", "prune", "tags", "follow-tags",
                    "all", "branches", "mirror")
ASSIGNMENT = re.compile(r"^[A-Za-z_]\w*\+?=")
HEREDOC_WORD = re.compile(r"-?[ \t]*(?:'([^'\n]*)'|\"([^\"\n]*)\"|\\?([A-Za-z_][\w.-]*))")
URL_OWNER = (
    re.compile(r"^(?:https?|ssh|git)://(?:[^@/]+@)?([^/:]+)(?::\d+)?/([^/]+)/"),
    re.compile(r"^(?:[\w.-]+@)?([\w.-]+):(?!//)([^/]+)/"),
)


class Verdict(NamedTuple):
    decision: str  # "deny" | "ask"
    reason: str


def ask(reason: str) -> Verdict:
    return Verdict("ask", reason)


# --- reading the command ------------------------------------------------------


class ParseError(ValueError):
    pass


class Word(str):
    """A shell word; dynamic when its value is only known once the shell runs."""

    dynamic = False


class Command:
    def __init__(self) -> None:
        self.words: list[Word] = []
        self.subshells: list[list[Command]] = []


class _Reader:
    """Splits one level of shell text into commands, up to `closer`."""

    def __init__(self, text: str, start: int = 0, closer: str = "") -> None:
        self.text, self.i, self.closer = text, start, closer
        self.commands: list[Command] = []
        self.command = Command()
        self.chars: list[str] | None = None
        self.dynamic = False
        self.redirect = False
        self.heredocs: list[tuple[str, bool, Command]] = []

    def add(self, text: str, dynamic: bool = False) -> None:
        if self.chars is None:
            self.chars = []
        self.chars.append(text)
        self.dynamic = self.dynamic or dynamic

    def end_word(self) -> None:
        if self.chars is None:
            return
        if self.redirect:
            self.redirect = False
        else:
            word = Word("".join(self.chars))
            word.dynamic = self.dynamic
            self.command.words.append(word)
        self.chars, self.dynamic = None, False

    def end_command(self) -> None:
        self.end_word()
        self.redirect = False
        if self.command.words or self.command.subshells:
            self.commands.append(self.command)
        self.command = Command()

    def nested(self, start: int, closer: str) -> list[Command]:
        reader = _Reader(self.text, start, closer)
        commands = reader.read()
        self.i = reader.i
        return commands

    def substitution(self, skip: int, closer: str) -> None:
        self.command.subshells.append(self.nested(self.i + skip, closer))
        self.add("$", dynamic=True)

    def read(self) -> list[Command]:
        text = self.text
        while self.i < len(text):
            char, rest = text[self.i], text[self.i + 1:self.i + 2]
            if char == self.closer:
                self.i += 1
                self.end_command()
                self.read_heredocs()
                return self.commands
            if char == "\\":
                if rest != "\n":
                    self.add(rest)
                self.i += 2
            elif char == "'":
                end = text.find("'", self.i + 1)
                if end < 0:
                    raise ParseError("unterminated quote")
                self.add(text[self.i + 1:end])
                self.i = end + 1
            elif char == '"':
                self.double_quoted()
            elif char == "$" and rest == "(":
                self.substitution(2, ")")
            elif char == "`":
                self.substitution(1, "`")
            elif char == "$":
                self.add(char, dynamic=True)
                self.i += 1
            elif char == "#" and self.chars is None:
                end = text.find("\n", self.i)
                self.i = len(text) if end < 0 else end
            elif char in " \t\r":
                self.end_word()
                self.i += 1
            elif char == "\n":
                self.end_command()
                self.i += 1
                self.read_heredocs()
            elif text.startswith("<<", self.i) and not text.startswith("<<<", self.i):
                self.heredoc()
            elif char in "<>" or (char == "&" and rest == ">"):
                self.redirection()
            elif char in ";&|)":
                self.end_command()
                self.i += 1
            elif char == "(":
                self.end_command()
                self.command.subshells.append(self.nested(self.i + 1, ")"))
                self.end_command()
            else:
                self.add(char)
                self.i += 1
        if self.closer:
            raise ParseError("unterminated group")
        self.end_command()
        self.read_heredocs()
        return self.commands

    def double_quoted(self) -> None:
        text = self.text
        self.add("")
        self.i += 1
        while self.i < len(text):
            char, rest = text[self.i], text[self.i + 1:self.i + 2]
            if char == '"':
                self.i += 1
                return
            if char == "\\" and rest and rest in '"\\$`\n':
                if rest != "\n":
                    self.add(rest)
                self.i += 2
            elif char == "$" and rest == "(":
                self.substitution(2, ")")
            elif char == "`":
                self.substitution(1, "`")
            else:
                self.add(char, dynamic=char == "$")
                self.i += 1
        raise ParseError("unterminated quote")

    def redirection(self) -> None:
        if self.chars is not None and "".join(self.chars).isdigit():
            self.chars = None  # the file descriptor of `2>&1`
        self.end_word()
        if self.text.startswith(("<(", ">("), self.i):
            self.substitution(2, ")")
            return
        while self.i < len(self.text) and self.text[self.i] in "<>&|":
            self.i += 1
        self.redirect = True

    def heredoc(self) -> None:
        self.end_word()
        match = HEREDOC_WORD.match(self.text, self.i + 2)
        if match is None:  # a shift inside $(( )), not a heredoc
            self.i += 2
            return
        delimiter = next(g for g in match.groups() if g is not None)
        expands = match.group(3) is not None and "\\" not in match.group(0)
        self.heredocs.append((delimiter, match.group(0).startswith("-"), expands, self.command))
        self.i = match.end()

    def expansions(self) -> list[list[Command]]:
        """What bash runs while expanding the body of an unquoted heredoc."""
        while self.i < len(self.text):
            char, rest = self.text[self.i], self.text[self.i + 1:self.i + 2]
            if char == "\\":
                self.i += 2
            elif char == "$" and rest == "(":
                self.substitution(2, ")")
            elif char == "`":
                self.substitution(1, "`")
            else:
                self.i += 1
        return self.command.subshells

    def read_heredocs(self) -> None:
        pending, self.heredocs = self.heredocs, []
        for delimiter, strip_tabs, expands, command in pending:
            lines, position = [], self.i
            while position < len(self.text):
                end = self.text.find("\n", position)
                end = len(self.text) if end < 0 else end
                line = self.text[position:end]
                position = end + 1
                if (line.lstrip("\t") if strip_tabs else line) == delimiter:
                    self.i = min(position, len(self.text))
                    # Only a shell runs its input; for anything else it is data,
                    # apart from the substitutions an unquoted delimiter allows.
                    if any(os.path.basename(w) in SHELLS for w in command.words):
                        command.subshells.append(parse("\n".join(lines)))
                    elif expands:
                        command.subshells += _Reader("\n".join(lines)).expansions()
                    break
                lines.append(line)
            # With no closing line, the text is left to be read as commands.


def parse(text: str) -> list[Command]:
    return _Reader(text).read()


# --- git ----------------------------------------------------------------------


class Repo:
    def __init__(self, path: str, options: list[str]) -> None:
        self.path, self.options = path, options

    def query(self, *args: str) -> str | None:
        done = subprocess.run(
            ["git", "-C", self.path, *self.options, *args],
            capture_output=True, text=True, timeout=5,
        )
        return done.stdout.strip() if done.returncode == 0 else None

    def config(self, key: str) -> str | None:
        return self.query("config", "--get", key)


def url_owner(url: str) -> str | None:
    for pattern in URL_OWNER:
        match = pattern.match(url)
        if match:
            return f"{match.group(1)}/{match.group(2)}".lower()
    return None


def load_accounts(path: Path) -> frozenset[str]:
    """Owners ("host/account") of personal repos; none known means all are work."""
    try:
        accounts = json.loads(path.read_text())["personal_accounts"]
        if not isinstance(accounts, list):
            return frozenset()
    except (OSError, ValueError, KeyError, TypeError):
        return frozenset()
    return frozenset(a.lower().rstrip("/") for a in accounts if isinstance(a, str))


class Push(NamedTuple):
    flags: set[str]
    repo_option: str | None
    positional: list[Word]


def parse_push(args: list[Word]) -> Push:
    short = {"f": "force", "d": "delete", "n": "dry-run", "h": "help"}
    flags: set[str] = set()
    positional: list[Word] = []
    repo_option = None
    rest = iter(args)
    for arg in rest:
        if arg == "--":
            positional.extend(rest)
        elif arg.startswith("--"):
            name, equals, value = arg[2:].partition("=")
            if name in ("push-option", "receive-pack", "exec", "repo"):
                value = value if equals else next(rest, "")
                if name == "repo":
                    repo_option = value
            else:
                # git accepts a shortened flag, so count every risky one it could mean.
                meant = [f for f in RISKY_PUSH_FLAGS if f.startswith(name)]
                for flag in [name] if name in meant or not meant else meant:
                    flags.add("force" if flag == "force-with-lease" else flag)
        elif arg.startswith("-") and len(arg) > 1:
            for position, letter in enumerate(arg[1:], start=1):
                if letter == "o":
                    if position == len(arg) - 1:
                        next(rest, None)
                    break
                flags.add(short.get(letter, letter))
        else:
            positional.append(arg)
    return Push(flags, repo_option, positional)


def judge_push(args: list[Word], repo: Repo, switched: bool,
               accounts: frozenset[str]) -> Verdict | None:
    push = parse_push(args)
    if push.flags & {"dry-run", "help"}:
        return None
    if repo.query("rev-parse", "--git-dir") is None:
        return ask("cannot tell which repository this push comes from")

    current = repo.query("symbolic-ref", "--quiet", "--short", "HEAD")
    named = push.positional[0] if push.positional else push.repo_option
    remote = named or next(filter(None, (
        current and repo.config(f"branch.{current}.pushRemote"),
        repo.config("remote.pushDefault"),
        current and repo.config(f"branch.{current}.remote"),
    )), "origin")
    if getattr(remote, "dynamic", False):
        return ask("cannot tell which remote this push goes to")
    listed = repo.query("remote", "get-url", "--push", "--all", remote)
    if listed:
        urls = listed.splitlines()
    elif any(mark in remote for mark in (":", "/")) or remote.startswith("."):
        urls = [remote]
    else:
        return ask(f"unknown remote '{remote}'")
    personal = all(url_owner(url) in accounts for url in urls)

    head = repo.query("symbolic-ref", "--quiet", f"refs/remotes/{remote}/HEAD")
    prefix = f"refs/remotes/{remote}/"
    defaults = {"main", "master"}
    if head and head.startswith(prefix):
        defaults.add(head[len(prefix):])

    reasons: list[str] = []
    branches: list[str] = []
    reaches_default = bool(push.flags & {"all", "branches", "mirror"})
    if "force" in push.flags:
        reasons.append("force-push")
    if "prune" in push.flags:
        reasons.append("deletes remote refs")
    if push.flags & {"tags", "follow-tags"}:
        reasons.append("pushes tags")

    refspecs = list(push.positional[1:])
    unknown_current = switched or current is None
    cannot_tell = "cannot tell which branch this push updates"

    index = 0
    while index < len(refspecs):
        spec, dynamic = str(refspecs[index]), refspecs[index].dynamic
        index += 1
        if spec == "tag" and index < len(refspecs):
            spec = "refs/tags/" + refspecs[index]
            index += 1
        if dynamic:
            reasons.append(cannot_tell)
            continue
        if spec.startswith("+"):
            reasons.append("force-push")
            spec = spec[1:]
        source, colon, target = spec.rpartition(":")
        if colon and not source and not target:
            reaches_default = True  # ":" pushes every matching branch
            continue
        if (colon and not source) or "delete" in push.flags:
            reasons.append("deletes a remote ref")
        if "*" in target:
            reaches_default = True
            continue
        if not colon and target in ("HEAD", "@"):
            if unknown_current:
                reasons.append(cannot_tell)
                continue
            target = current
        if target.startswith("refs/tags/") or (
            not target.startswith("refs/")
            and repo.query("show-ref", "--verify", f"refs/tags/{target}") is not None
        ):
            reasons.append("pushes tags")
            continue
        for lead in ("refs/heads/", "heads/"):
            if target.startswith(lead):
                target = target[len(lead):]
                break
        if not target.startswith("refs/"):
            branches.append(target)

    if not refspecs and not reaches_default and "tags" not in push.flags:
        mode = repo.config("push.default")
        if repo.config(f"remote.{remote}.mirror") == "true" or mode == "matching":
            reaches_default = True
        elif repo.config(f"remote.{remote}.push") is not None:
            reasons.append(cannot_tell)
        elif mode == "nothing":
            pass
        elif unknown_current:
            reasons.append(cannot_tell)
        elif mode in ("upstream", "tracking"):
            merge = repo.config(f"branch.{current}.merge") or current
            branches.append(re.sub(r"^refs/heads/", "", merge))
        else:
            branches.append(current)

    if reaches_default or any(branch in defaults for branch in branches):
        if personal:
            return ask("push to the default branch of a personal repo")
        return Verdict("deny", "direct push to the default branch of a work repo; "
                               "push a new branch and open a pull request")
    if branches and head is None:
        reasons.append(f"the default branch of '{remote}' is unknown "
                       f"(run `git remote set-head {remote} -a`)")
    return ask("; ".join(dict.fromkeys(reasons))) if reasons else None


# --- gh -----------------------------------------------------------------------

GH_FIELDS = {"-f", "-F", "--field", "--raw-field"}
GH_OTHER_VALUES = {"-H", "--header", "-q", "--jq", "-t", "--template", "-p", "--preview",
                   "--hostname", "--cache", "-R", "--repo"}
REF_WRITES = re.compile(
    r"(^|/)(pulls/[^/]+/merge|merges|merge-upstream|git/refs(/.*)?|contents(/.*)?)$")
REF_MUTATIONS = re.compile(
    r"\b(mergePullRequest|mergeBranch|createRef|updateRefs?|deleteRef|"
    r"createCommitOnBranch|enablePullRequestAutoMerge|enqueuePullRequest)\b")


def judge_gh(args: list[Word]) -> Verdict | None:
    positional: list[Word] = []
    rest = iter(args)
    for arg in rest:
        if arg in ("-R", "--repo"):
            next(rest, None)
        elif not arg.startswith("-"):
            positional.append(arg)
        if len(positional) == 3:
            break
    if positional[:2] == ["pr", "merge"]:
        return None if "--help" in args else ask("merges a pull request")
    if positional[:2] == ["repo", "sync"] and len(positional) == 3:
        return ask("updates a branch of a remote repository")
    if positional[:1] == ["api"]:
        return judge_gh_api(args[args.index("api") + 1:])
    return None


def judge_gh_api(args: list[Word]) -> Verdict | None:
    method: Word | None = None
    endpoint: Word | None = None
    fields: list[Word] = []
    from_file = False
    rest = iter(args)
    for arg in rest:
        if not arg.startswith("-"):
            endpoint = endpoint if endpoint is not None else arg
            continue
        if arg.startswith("--"):
            name, equals, value = arg.partition("=")
        else:
            name, value = arg[:2], arg[2:]
            equals, value = value, value[1:] if value.startswith("=") else value
        if name not in GH_FIELDS | GH_OTHER_VALUES | {"-X", "--method", "--input"}:
            continue
        if equals:
            attached = Word(value)
            attached.dynamic = arg.dynamic
        else:
            attached = next(rest, Word(""))
        if name in ("-X", "--method"):
            method = attached
        elif name in GH_FIELDS:
            fields.append(attached)
        elif name == "--input":
            from_file = True

    path = re.sub(r"^https?://[^/]+", "", str(endpoint or "")).split("?")[0].strip("/")
    if path == "graphql":
        if from_file or any(
            f.startswith("query=") and (f.startswith("query=@") or f.dynamic) for f in fields
        ):
            return ask("cannot read this GraphQL query")
        if any(REF_MUTATIONS.search(f) for f in fields):
            return ask("changes a branch or merges through the GitHub API")
        return None
    if method is not None and not method.dynamic:
        writes = method.upper() not in ("GET", "HEAD")
    else:
        writes = method is not None or bool(fields) or from_file
    if not writes:
        return None
    if endpoint is not None and endpoint.dynamic and path.startswith("$"):
        return ask("cannot tell what this API call changes")
    if REF_WRITES.search(path):
        return ask("changes a branch or merges through the GitHub API")
    return None


# --- walking the command ------------------------------------------------------


class Shell:
    """What is known about the shell at one point of a command."""

    def __init__(self, cwd: str | None, accounts: frozenset[str],
                 switched: list[bool] | None = None, depth: int = 0) -> None:
        self.cwd, self.accounts, self.depth = cwd, accounts, depth
        # Shared with subshells: a branch switch there moves this shell too.
        self.switched = switched if switched is not None else [False]

    def child(self) -> Shell:
        return Shell(self.cwd, self.accounts, self.switched, self.depth + 1)

    def run(self, commands: list[Command]) -> list[Verdict]:
        if self.depth > 8:
            return [ask("command is nested too deeply to check")]
        found: list[Verdict] = []
        for command in commands:
            for subshell in command.subshells:
                found += self.child().run(subshell)
            found += self.judge(command.words)
        return found

    def resolve(self, base: str | None, target: Word) -> str | None:
        if target.dynamic or target == "-":
            return None
        path = os.path.expanduser(target)
        if not os.path.isabs(path):
            if base is None:
                return None
            path = os.path.join(base, path)
        return path if os.path.isdir(path) else None

    def judge(self, words: list[Word]) -> list[Verdict]:
        start = 0
        while start < len(words) and (words[start] in KEYWORDS or ASSIGNMENT.match(words[start])):
            start += 1
        env = words[:start]
        words = words[start:]
        if words and os.path.basename(words[0]) in WRAPPERS:
            known = SHELLS | {"git", "gh", "eval"}
            at = next((i for i, w in enumerate(words) if os.path.basename(w) in known), None)
            if at is None:
                return []
            if any(os.path.basename(w) == "xargs" for w in words[:at]):
                unknown = Word("$")  # more arguments arrive on standard input
                unknown.dynamic = True
                words = words + [unknown]
            env, words = env + words[:at], words[at:]
        if not words:
            return []
        name, args = os.path.basename(words[0]), words[1:]
        if name in ("cd", "pushd"):
            targets = [a for a in args if a == "-" or not a.startswith("-")]
            self.cwd = self.resolve(self.cwd, targets[0] if targets else Word("~"))
        elif name == "popd":
            self.cwd = None
        elif name in SHELLS:
            for position, arg in enumerate(args[:-1]):
                if re.match(r"^-[a-z]*c$", arg):
                    return self.child().run(parse(args[position + 1]))
        elif name == "eval":
            return self.child().run(parse(" ".join(args)))
        elif name == "git":
            hidden = any(w.startswith(("GIT_DIR=", "GIT_WORK_TREE=")) for w in env)
            return self.judge_git(args, None if hidden else self.cwd)
        elif name == "gh":
            if "pr" in args and "checkout" in args:
                self.switched[0] = True
            verdict = judge_gh(args)
            return [verdict] if verdict else []
        return []

    def judge_git(self, args: list[Word], directory: str | None) -> list[Verdict]:
        options: list[str] = []
        rest = list(args)
        while rest and rest[0].startswith("-"):
            flag = rest.pop(0)
            if flag in ("-C", "-c") and rest:
                value = rest.pop(0)
                if flag == "-C":
                    directory = self.resolve(directory, value)
                else:
                    options += ["-c", str(value)]
            elif flag.split("=")[0] in ("--git-dir", "--work-tree"):
                if "=" not in flag and rest:
                    rest.pop(0)
                directory = None
        if not rest:
            return []
        sub, args = str(rest[0]), rest[1:]
        if sub == "switch" or (sub == "checkout" and "--" not in args) or (
            sub == "branch" and any(a in ("-m", "-M", "--move") for a in args)
        ) or (  # `rebase <upstream> <branch>` checks <branch> out first
            sub == "rebase" and sum(not a.startswith("-") for a in args) >= 2
        ):
            self.switched[0] = True
        if sub == "send-pack" or (sub == "subtree" and "push" in args):
            return [ask(f"git {sub} pushes without the usual push checks")]
        if sub == "push":
            if directory is None:
                return [ask("cannot tell which repository this push comes from")]
            verdict = judge_push(args, Repo(directory, options), self.switched[0], self.accounts)
            return [verdict] if verdict else []
        alias = Repo(directory, options).config(f"alias.{sub}") if directory else None
        if alias is None:
            return []
        shell = self.child()
        shell.cwd = directory
        if alias.startswith("!"):
            return shell.run(parse(" ".join([alias[1:], *args])))
        expanded = [c for command in parse(alias) for c in command.words]
        if shell.depth > 8:
            return [ask("git alias expands too deeply to check")]
        return shell.judge_git([Word(o) for o in options] + expanded + args, directory)


def evaluate(command: str, cwd: str, accounts: frozenset[str]) -> Verdict | None:
    """The strictest verdict on any part of `command`, or None for no opinion."""
    try:
        found = Shell(cwd, accounts).run(parse(command))
    except ParseError:
        if re.search(r"\b(git|gh)\b", command):
            return ask("cannot read this command well enough to check it")
        return None
    for decision in ("deny", "ask"):
        for verdict in found:
            if verdict.decision == decision:
                return verdict
    return None


def main(stdin: TextIO, stdout: TextIO) -> int:
    command = ""
    try:
        event = json.load(stdin)
        if not isinstance(event, dict) or event.get("tool_name") != "Bash":
            return 0
        command = str(event["tool_input"]["command"])
        accounts = load_accounts(Path.home() / ".claude" / "git-guard.json")
        verdict = evaluate(command, event.get("cwd") or os.getcwd(), accounts)
    except Exception as error:  # a crash would silently allow the command
        verdict = None
        if re.search(r"\b(git|gh)\b", command):
            verdict = ask(f"could not check this command ({type(error).__name__})")
    if verdict:
        json.dump({"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": verdict.decision,
            "permissionDecisionReason": f"git_guard: {verdict.reason}",
        }}, stdout)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.stdin, sys.stdout))
