#!/usr/bin/env python3
"""Claude Code PreToolUse hook that guards pushes, merges and deploy commands.

It reads the text of a Bash command, so it catches mistakes; it is not a
security boundary. Anything about a push it cannot work out is put to the user.
"""

# Needs Python 3.14+ (run it through claude/scripts/pyrun), but must still parse
# and start on 3.9: on an older Python, main() asks instead of failing open,
# and a hook that fails to start lets every command through.
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from fnmatch import fnmatchcase
from pathlib import Path
from typing import NamedTuple, TextIO

SHELLS = {"sh", "bash", "zsh", "dash"}
KEYWORDS = {"if", "then", "else", "elif", "fi", "while", "until", "do", "done", "!", "{", "}"}
WRAPPERS = {"env", "command", "builtin", "nohup", "time", "timeout", "sudo", "nice",
            "stdbuf", "setsid", "exec", "xargs", "coproc", "find",
            "doas", "chrt", "ionice", "taskset"}
RISKY_PUSH_FLAGS = ("force", "force-with-lease", "delete", "prune", "tags", "follow-tags",
                    "all", "branches", "mirror")
AUTO_MERGE_OPTIONS = ("merge_request.auto_merge", "merge_request.merge_when_pipeline_succeeds")
# The tools whose commands are judged; a command naming none of them is left alone.
TOOLS = {"git", "gh", "glab", "az"}
MENTIONS_TOOL = re.compile(r"\b(git|gh|glab|az)\b")
ASSIGNMENT = re.compile(r"^[A-Za-z_]\w*\+?=")
HEREDOC_WORD = re.compile(r"-?[ \t]*(?:'([^'\n]*)'|\"([^\"\n]*)\"|\\?([A-Za-z_][\w.-]*))")
URL_OWNER = (
    re.compile(r"^(?:https?|ssh|git)://(?:[^@/]+@)?([^/:]+)(?::\d+)?/([^/]+)/"),
    re.compile(r"^(?:[\w.-]+@)?([\w.-]+):(?!//)([^/]+)/"),
)
URL_REPO = tuple(re.compile(p.pattern + r"([^/]+?)(?:\.git)?/?$") for p in URL_OWNER)
PR_URL = re.compile(r"^https?://([^/]+)/([^/]+)/([^/]+)/pull/\d+(?:[/?#].*)?$")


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
        self.alone = True  # False in a pipeline or the background, where shells differ on `cd`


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
        self.piped = False  # the next command reads a pipe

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
            if self.piped:
                self.command.alone, self.piped = False, False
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
            elif char in "&|" and rest == char:  # && and ||
                self.end_command()
                self.i += 2
            elif char in "&|":
                self.command.alone = False
                self.end_command()
                self.piped = self.piped or char == "|"
                self.i += 1
            elif char in ";)":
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


def url_repo(url: str) -> str | None:
    """The "host/owner/repo" a remote URL points at."""
    for pattern in URL_REPO:
        match = pattern.match(url)
        if match:
            return "/".join(match.groups()).lower()
    return None


def repo_name(name: str) -> str | None:
    """`name` ("host/owner/repo", lowercase, no .git) if it has that shape."""
    name = re.sub(r"\.git$", "", name.lower().rstrip("/"))
    parts = name.split("/")
    return name if len(parts) == 3 and all(parts) else None


class Config(NamedTuple):
    """Per-machine settings. With no accounts known, every repo is work."""

    accounts: frozenset[str] = frozenset()  # "host/account" of personal repos
    protected: tuple[str, ...] = ()  # branch patterns guarded like the default
    merge_allowed: frozenset[str] = frozenset()  # "host/owner/repo" where `gh pr merge` may run
    unreadable: bool = False


def load_config(path: Path) -> Config:
    try:
        data = json.loads(path.read_text())
    except FileNotFoundError:
        return Config()
    except (OSError, ValueError):
        return Config(unreadable=True)
    # A misspelled key or a stray value would silently drop what it meant to guard.
    if not isinstance(data, dict) or set(data) - {
        "personal_accounts", "protected_branches", "merge_allowed_repos"
    }:
        return Config(unreadable=True)
    accounts = data.get("personal_accounts", [])
    protected = data.get("protected_branches", [])
    merge_allowed = data.get("merge_allowed_repos", [])
    if not all(
        isinstance(names, list) and all(isinstance(n, str) for n in names)
        for names in (accounts, protected, merge_allowed)
    ):
        return Config(unreadable=True)
    repos = [repo_name(r) for r in merge_allowed]
    if None in repos:
        return Config(unreadable=True)
    return Config(
        frozenset(a.lower().rstrip("/") for a in accounts), tuple(protected), frozenset(repos)
    )


def attached(value: str, source: Word) -> Word:
    """A value cut out of `source`, as dynamic as the word it came from."""
    word = Word(value)
    word.dynamic = source.dynamic
    return word


class Push(NamedTuple):
    flags: set[str]
    repo_option: str | None
    positional: list[Word]
    options: list[Word]  # push options, sent to the server


def parse_push(args: list[Word]) -> Push:
    short = {"f": "force", "d": "delete", "n": "dry-run", "h": "help"}
    flags: set[str] = set()
    positional: list[Word] = []
    options: list[Word] = []
    repo_option = None
    rest = iter(args)
    for arg in rest:
        if arg == "--":
            positional.extend(rest)
        elif arg.startswith("--"):
            name, equals, value = arg[2:].partition("=")
            if name.startswith("push-o"):
                options.append(attached(value, arg) if equals else next(rest, Word("")))
            elif name in ("receive-pack", "exec", "repo"):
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
                    value = arg[position + 1:]
                    options.append(attached(value, arg) if value else next(rest, Word("")))
                    break
                flags.add(short.get(letter, letter))
        else:
            positional.append(arg)
    return Push(flags, repo_option, positional, options)


def judge_push_options(options: list[Word]) -> list[str]:
    reasons = []
    for option in options:
        name, _, value = option.partition("=")
        if name in AUTO_MERGE_OPTIONS and value.lower() != "false":
            reasons.append("queues an automatic merge")
        elif name.startswith("$"):
            reasons.append("cannot tell what this push option does")
    return reasons


def judge_push(args: list[Word], repo: Repo, switched: bool,
               config: Config) -> Verdict | None:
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
    personal = all(url_owner(url) in config.accounts for url in urls)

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
    reasons += judge_push_options(push.options or [
        Word(o) for o in (repo.query("config", "--get-all", "push.pushOption") or "").splitlines()
    ])
    if config.unreadable:
        reasons.append("~/.claude/git-guard.json is invalid, so protected branches are unknown")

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

    if reaches_default or any(
        branch in defaults or any(fnmatchcase(branch, p) for p in config.protected)
        for branch in branches
    ):
        if personal:
            return ask("push to a default or protected branch of a personal repo")
        return Verdict("deny", "direct push to a default or protected branch of a work repo; "
                               "push a new branch and open a pull request")
    if branches and head is None:
        reasons.append(f"the default branch of '{remote}' is unknown "
                       f"(run `git remote set-head {remote} -a`)")
    return ask("; ".join(dict.fromkeys(reasons))) if reasons else None


# --- gh and glab --------------------------------------------------------------

API_FIELDS = {"-f", "-F", "--field", "--raw-field", "--form"}
API_OTHER_VALUES = {"-H", "--header", "-q", "--jq", "-t", "--template", "-p", "--preview",
                    "--hostname", "--cache", "-R", "--repo", "--output"}
GH_REF_WRITES = re.compile(
    r"(^|/)(pulls/[^/]+/merge|merges|merge-upstream|git/refs(/.*)?|contents(/.*)?)$")
GH_DEPLOY_WRITES = re.compile(
    r"(^|/)(branches/.+/(protection(/.*)?|rename)|rulesets(/.*)?|dispatches|"
    r"releases(/.*)?|deployments(/.*)?|"
    r"actions/runs/[^/]+/(approve|pending_deployments|deployment_protection_rule))$")
GH_REF_MUTATIONS = re.compile(
    r"\b(mergePullRequest|mergeBranch|createRef|updateRefs?|deleteRef|"
    r"createCommitOnBranch|enablePullRequestAutoMerge|enqueuePullRequest)\b")
GH_DEPLOY_MUTATIONS = re.compile(
    r"\b((create|update|delete)(BranchProtectionRule|RepositoryRuleset)|createDeployment)\b")
GLAB_WRITES = re.compile(
    r"(^|/)(merge_requests/[^/]+/merge|merge_trains(/.*)?|"
    r"repository/(branches|files|commits|tags|merged_branches)(/.*)?|"
    r"protected_(branches|tags)(/.*)?|releases(/.*)?|deployments(/.*)?|"
    r"pipeline|trigger/pipeline|(jobs|pipeline_schedules)/[^/]+/play)$")
GITHUB_CHANGE = "changes a branch or merges through the GitHub API"
DEPLOY_CHANGE = "deploys, publishes or changes branch protection through the GitHub API"
GITLAB_CHANGE = "merges, deploys or changes a branch through the GitLab API"


def subcommand(args: list[Word]) -> list[str]:
    """The first three words that are neither flags nor the repository flag's value."""
    positional: list[str] = []
    rest = iter(args)
    for arg in rest:
        if arg in ("-R", "--repo"):
            next(rest, None)
        elif not arg.startswith("-"):
            positional.append(arg)
        if len(positional) == 3:
            break
    return positional


MERGES_PR = ask("merges a pull request")
# Commands that may change the environment gh runs in for the rest of the command.
ENV_CHANGERS = {"export", "declare", "typeset", "local", "readonly", "set", "unset",
                "source", ".", "eval", "alias"}
# `gh pr merge` options that take a value (the rest are switches), and the repo flag.
PR_MERGE_LONG_VALUES = {"author-email", "body", "body-file", "match-head-commit", "subject", "repo"}
PR_MERGE_SHORT_VALUES = {"A", "b", "F", "t", "R"}


def gh_repo_flag(value: Word) -> str | None:
    """The "host/owner/repo" named by gh's `--repo` value."""
    if value.dynamic:
        return None
    if "://" in value or "@" in value:
        return url_repo(value)
    if value.count("/") == 1:
        value = Word("github.com/" + value)
    return repo_name(value)


def suffix(arg: Word, start: int) -> Word:
    """`arg[start:]`, still marked dynamic if `arg` was."""
    value = Word(arg[start:])
    value.dynamic = arg.dynamic
    return value


def gh_pr_merge_target(args: list[Word]) -> tuple[bool, str | None]:
    """Read `gh ... pr merge` args as (readable, the one repo they name, if any).

    The repo comes from `--repo` or a pull request URL; none means the
    current directory's. Unreadable: a repo flag twice, a value that is not
    known, or more than one pull request.
    """
    repos: list[str | None] = []
    selectors: list[Word] = []
    rest = iter(args)
    for arg in rest:
        if arg.dynamic and arg.startswith("-"):
            return False, None  # `-$X` may be any flag
        if arg == "--":
            selectors += rest
        elif arg.startswith("--"):
            name, equals, _ = arg[2:].partition("=")
            if name in PR_MERGE_LONG_VALUES:
                value = suffix(arg, 3 + len(name)) if equals else next(rest, Word(""))
                if name == "repo":
                    repos.append(gh_repo_flag(value))
        elif arg.startswith("-") and len(arg) > 1:
            # A cluster of switches; a letter that takes a value ends it (`-dRo/r`, `-dR o/r`).
            for at, letter in enumerate(arg[1:], start=1):
                if letter in PR_MERGE_SHORT_VALUES:
                    attached = arg[at + 1:at + 2] == "="  # `-R=` sets an empty value
                    tail = suffix(arg, at + 1 + attached)
                    value = tail if tail or attached else next(rest, Word(""))
                    if letter == "R":
                        repos.append(gh_repo_flag(value))
                    break
        else:
            selectors.append(arg)
    selectors = selectors[2:]  # the "pr" and "merge" words
    if len(repos) > 1 or None in repos or len(selectors) > 1:
        return False, None
    if selectors:
        if selectors[0].dynamic:
            return False, None
        match = PR_URL.match(selectors[0])
        if match:
            repos.append("/".join(match.groups()).lower())
        elif "://" in selectors[0]:
            return False, None
    if len(set(repos)) > 1:
        return False, None
    return True, repos[0] if repos else None


def judge_gh(args: list[Word]) -> Verdict | None:
    words = subcommand(args)
    if words[:1] == ["api"]:
        return judge_gh_api(args[args.index("api") + 1:])
    if "--help" in args:
        return None
    if words[:2] == ["pr", "merge"]:
        return MERGES_PR
    if words[:2] == ["repo", "sync"] and len(words) == 3:
        return ask("updates a branch of a remote repository")
    if words[:2] == ["workflow", "run"]:
        return ask("starts a workflow, which may deploy")
    if words[:2] in (["release", "create"], ["release", "new"]):
        return ask("publishes a release")
    if words[:2] == ["release", "edit"] and any(publishes_draft(a) for a in args):
        return ask("publishes a draft release")
    return None


def publishes_draft(arg: Word) -> bool:
    name, equals, value = arg.partition("=")
    if name not in ("--draft", "-d") or not equals:
        return False
    return arg.dynamic or value.lower() in ("false", "f", "0")


def judge_glab(args: list[Word]) -> Verdict | None:
    words = subcommand(args)
    if words[:1] == ["api"]:
        return judge_glab_api(args[args.index("api") + 1:])
    if "--help" in args or "-h" in args:
        return None
    group, action = (words + ["", ""])[:2]
    if group == "mr" and action in ("merge", "accept"):
        return ask("merges a merge request")
    if group == "mr" and action in ("create", "new") and any(
        a == "--auto-merge" or (a.startswith("--auto-merge=") and not a.endswith("=false"))
        for a in args
    ):
        return ask("queues an automatic merge")
    if (group in ("ci", "pipe", "pipeline")
            and action in ("run", "create", "trigger", "run-trig")) or (
            group in ("schedule", "sched", "skd") and action == "run"):
        return ask("starts a pipeline or job, which may deploy")
    if group == "release" and action == "create":
        return ask("publishes a release")
    return None


class ApiCall(NamedTuple):
    method: Word | None
    endpoint: Word | None
    path: str
    fields: list[Word]
    from_file: bool

    def writes(self) -> bool:
        if self.method is not None and not self.method.dynamic:
            return self.method.upper() not in ("GET", "HEAD")
        return self.method is not None or bool(self.fields) or self.from_file

    def unreadable_query(self) -> bool:
        return self.from_file or any(
            f.startswith("query=") and (f.startswith("query=@") or f.dynamic)
            for f in self.fields
        )


def parse_api(args: list[Word]) -> ApiCall:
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
        if name not in API_FIELDS | API_OTHER_VALUES | {"-X", "--method", "--input"}:
            continue
        given = attached(value, arg) if equals else next(rest, Word(""))
        if name in ("-X", "--method"):
            method = given
        elif name in API_FIELDS:
            fields.append(given)
        elif name == "--input":
            from_file = True
    path = re.sub(r"^https?://[^/]+", "", str(endpoint or "")).split("?")[0].strip("/")
    return ApiCall(method, endpoint, path, fields, from_file)


def unknown_target(call: ApiCall) -> bool:
    return bool(call.endpoint is not None and call.endpoint.dynamic
                and call.path.startswith("$"))


def judge_gh_api(args: list[Word]) -> Verdict | None:
    call = parse_api(args)
    if call.path == "graphql":
        if call.unreadable_query():
            return ask("cannot read this GraphQL query")
        for pattern, reason in ((GH_REF_MUTATIONS, GITHUB_CHANGE),
                                (GH_DEPLOY_MUTATIONS, DEPLOY_CHANGE)):
            if any(pattern.search(f) for f in call.fields):
                return ask(reason)
        return None
    if not call.writes():
        return None
    if unknown_target(call):
        return ask("cannot tell what this API call changes")
    if GH_REF_WRITES.search(call.path):
        return ask(GITHUB_CHANGE)
    if GH_DEPLOY_WRITES.search(call.path):
        return ask(DEPLOY_CHANGE)
    return None


def judge_glab_api(args: list[Word]) -> Verdict | None:
    call = parse_api(args)
    if call.path.endswith("graphql"):
        if call.unreadable_query():
            return ask("cannot read this GraphQL query")
        if any(re.search(r"\bmutation\b", f) for f in call.fields):
            return ask(GITLAB_CHANGE)
        return None
    if not call.writes():
        return None
    if unknown_target(call):
        return ask("cannot tell what this API call changes")
    return ask(GITLAB_CHANGE) if GLAB_WRITES.search(call.path) else None


# --- az -----------------------------------------------------------------------


def judge_az(args: list[Word]) -> Verdict | None:
    if "--help" in args or "-h" in args:
        return None
    first_flag = next((i for i, a in enumerate(args) if a.startswith("-")), len(args))
    words, flags = args[:first_flag], args[first_flag:]
    if words[:2] == ["pipelines", "run"] or words[:3] in (
        ["pipelines", "build", "queue"], ["pipelines", "release", "create"]
    ):
        return ask("starts a pipeline or release, which may deploy")
    if words[:3] in (["repos", "ref", "delete"], ["repos", "ref", "create"]):
        return ask("changes a branch of a remote repository")
    if words[:3] not in (["repos", "pr", "update"], ["repos", "pr", "create"]):
        return None
    for position, flag in enumerate(flags):
        name, equals, value = flag.partition("=")
        following = flags[position + 1] if position + 1 < len(flags) else Word("")
        given = attached(value, flag) if equals else following
        if given.startswith("-"):
            given = Word("")
        # az accepts a shortened flag.
        if len(name) >= 5 and "--status".startswith(name):
            if given.dynamic or given.lower() == "completed":
                return ask("completes a pull request")
        elif len(name) >= 6 and ("--auto-complete".startswith(name)
                                 or "--bypass-policy".startswith(name)):
            if given.lower() != "false":
                return ask("completes a pull request, now or automatically")
    return None


JUDGES = {"gh": judge_gh, "glab": judge_glab, "az": judge_az}


# --- walking the command ------------------------------------------------------

# Wrappers that run their command in this shell, so a `cd` or `export` after them counts.
SHELL_WRAPPERS = {"builtin", "command", "time"}
MOVERS = {"cd", "pushd", "popd"}
DECLARERS = {"export", "declare", "typeset", "local", "readonly", "unset"}
# What a wrapper may run, so its options are skipped up to the first of these.
RUNS = SHELLS | TOOLS | WRAPPERS | {"eval"}
# Git variables that leave the repository, its config and the refs it pushes alone.
GIT_HARMLESS = re.compile(
    r"^GIT_(EDITOR|SEQUENCE_EDITOR|PAGER|TERMINAL_PROMPT|ASKPASS|SSH|SSH_COMMAND|SSH_VARIANT|"
    r"OPTIONAL_LOCKS|PROGRESS_DELAY|MERGE_AUTOEDIT|MERGE_VERBOSITY|FLUSH|CURL_VERBOSE|"
    r"LFS_SKIP_SMUDGE|ADVICE|TRACE\w*|AUTHOR_\w+|COMMITTER_\w+)$")
# How `env` and `sudo` read their options: "dir" moves the command, "away" moves it
# somewhere unknown, "shell" runs the words through a shell ("login": in another directory),
# "split" is `env -S`; "dir", "away=", "split", "unset" and "value" take an argument.
TAKES_VALUE = {"dir", "away=", "split", "unset", "value"}
ENV_SHORT = {"C": "dir", "S": "split", "u": "unset", "a": "value"}
ENV_LONG = {"chdir": "dir", "split-string": "split", "unset": "unset", "argv0": "value",
            "ignore-environment": "flag", "null": "flag", "debug": "flag",
            "default-signal": "flag", "ignore-signal": "flag", "block-signal": "flag",
            "list-signal-handling": "flag", "help": "flag", "version": "flag"}
SUDO_SHORT = {"D": "dir", "R": "away=", "i": "login", "s": "shell", "h": "optional",
              **{letter: "value" for letter in "aCcgprTtUu"}}
SUDO_LONG = {"chdir": "dir", "chroot": "away=", "login": "login", "shell": "shell",
             **{name: "value" for name in (
                 "auth-type", "close-from", "group", "login-class", "prompt", "role", "type",
                 "command-timeout", "other-user", "user")},
             **{name: "flag" for name in (
                 "askpass", "background", "bell", "preserve-env", "edit", "set-home", "help",
                 "host", "remove-timestamp", "reset-timestamp", "list", "non-interactive",
                 "preserve-groups", "stdin", "version", "validate")}}
DOAS_SHORT = {"s": "shell", "u": "value", "C": "value"}
# sudo and doas, which hand their command's words to a shell with -s or -i
XARGS_SHORT = {**{letter: "value" for letter in "adEILnPs"},
               **{letter: "optional" for letter in "eil"}}
XARGS_LONG = {**{name: "value" for name in (
                  "arg-file", "delimiter", "max-args", "max-procs", "max-chars", "process-slot-var")},
              **{name: "flag" for name in (
                  "eof", "replace", "max-lines", "null", "interactive", "no-run-if-empty", "exit",
                  "verbose", "show-limits", "open-tty", "help", "version")}}
WRAPPER_OPTIONS = {"env": (ENV_SHORT, ENV_LONG), "sudo": (SUDO_SHORT, SUDO_LONG),
                   "doas": (DOAS_SHORT, {}), "xargs": (XARGS_SHORT, XARGS_LONG),
                   "exec": ({"a": "value"}, {}),
                   "time": ({"o": "value", "f": "value"},
                            {"output": "value", "format": "value",
                             **{name: "flag" for name in (
                                 "append", "portability", "quiet", "verbose", "help", "version")}})}
# The options of read and mapfile that take a value (not a variable name).
READ_VALUES = {"read": "dptnNui", "mapfile": "dnOsuCc", "readarray": "dnOsuCc"}
READERS = {*READ_VALUES, "getopts", "printf"}
FIND_ACTIONS = {"-exec": True, "-ok": True, "-execdir": False, "-okdir": False}


def changes_git(word: str) -> bool:
    """Whether setting or unsetting `word` (NAME or NAME=value) may point git elsewhere."""
    name = word.split("=", 1)[0].rstrip("+")
    return "$" in name or (name.startswith("GIT_") and not GIT_HARMLESS.match(name))


def assigns_git(name: str, args: list[Word]) -> bool:
    """Whether a builtin that assigns a variable may assign a GIT_* one (or a nameref to it)."""
    if name in ("declare", "typeset", "local") and any(re.match(r"^-\w*n", a) for a in args):
        values = [a for a in args if not a.startswith("-")]
        return any("=" not in a or changes_git(a.split("=", 1)[1]) for a in values)
    if name == "printf":  # bash uses the last -v; check each
        return any(changes_git(args[position + 1] if arg == "-v" else arg[2:])
                   for position, arg in enumerate(args[:-1])
                   if arg.startswith("-v") and not arg.dynamic) or any(
                       a.dynamic and a.startswith("-") for a in args)
    if name == "getopts":
        return len(args) > 1 and changes_git(args[1])
    if name in READ_VALUES:
        return any(changes_git(target) for target in read_targets(args, READ_VALUES[name]))
    return False


def read_targets(args: list[Word], values: str) -> list[Word]:
    """The variable names `read`/`mapfile` assign: positional words and `-a NAME`."""
    targets: list[Word] = []
    rest = iter(args)
    for arg in rest:
        if arg == "--":
            targets += rest
        elif not arg.startswith("-") or len(arg) == 1 or arg.dynamic:
            targets.append(arg)
        else:
            for position, letter in enumerate(arg[1:], start=1):
                if letter == "a" or letter in values:
                    tail = suffix(arg, position + 1)
                    value = tail if tail else next(rest, Word(""))
                    if letter == "a":
                        targets.append(value)
                    break
    return targets


def set_reads_assignments(args: list[Word]) -> bool:
    """Whether `set` turns on -a (export every assignment) or -k (assignments after the name)."""
    rest = iter(args)
    for arg in rest:
        if arg.dynamic:
            return True
        if arg == "--" or arg in ("-", "+") or not arg.startswith(("-", "+")):
            return False  # what follows sets the positional parameters
        if re.match(r"^[-+]\w*[ka]", arg):
            return True
        if arg.endswith("o") and next(rest, "") in ("keyword", "allexport"):
            return True
    return False


def long_option(name: str, table: dict[str, str]) -> str:
    """The kind of the long option `name` abbreviates; "?" when unknown or ambiguous."""
    if name in table:
        return table[name]
    matches = [full for full in table if name and full.startswith(name)]
    return table[matches[0]] if len(matches) == 1 else "?"


def unknown_word() -> Word:
    word = Word("$")
    word.dynamic = True
    return word


class Shell:
    """What is known about the shell at one point of a command."""

    def __init__(self, cwd: str | None, config: Config,
                 switched: list[bool] | None = None, depth: int = 0) -> None:
        self.cwd, self.config, self.depth = cwd, config, depth
        # Shared with subshells: a branch switch there moves this shell too.
        self.switched = switched if switched is not None else [False]
        # Shared with subshells: something earlier may have changed gh's environment or remotes.
        self.gh_context_changed = [False]
        # Shared with subshells: something earlier may have pointed git at another repository
        # or config (GIT_DIR, GIT_CONFIG_*, a sourced file, a function named git).
        self.git_env_changed = [False]

    def child(self) -> Shell:
        child = Shell(self.cwd, self.config, self.switched, self.depth + 1)
        child.gh_context_changed = self.gh_context_changed
        child.git_env_changed = self.git_env_changed
        return child

    def run(self, commands: list[Command]) -> list[Verdict]:
        if self.depth > 8:
            return [ask("command is nested too deeply to check")]
        found: list[Verdict] = []
        for position, command in enumerate(commands):
            following = commands[position + 1] if position + 1 < len(commands) else None
            words = command.words
            lead = next((i for i, w in enumerate(words) if w not in KEYWORDS | {"time"}
                         and not (w == "-p" and i and words[i - 1] == "time")), len(words))
            if (len(words) - lead == 1 and following is not None and not following.words
                    and following.subshells == [[]]):
                self.defines(words[lead])  # `name() { ...; }`, also after `then`, `{`, ...
            for subshell in command.subshells:
                found += self.child().run(subshell)
            found += self.judge(command.words, command.alone)
        return found

    def defines(self, name: str) -> None:
        """A shell function named `name` is defined; one named like a tool replaces it."""
        if os.path.basename(name.removesuffix("()")) in TOOLS | WRAPPERS | MOVERS:
            self.git_env_changed[0] = self.gh_context_changed[0] = True

    def resolve(self, base: str | None, target: Word) -> str | None:
        if target.dynamic or target == "-":
            return None
        path = os.path.expanduser(target)
        if not os.path.isabs(path):
            if base is None:
                return None
            path = os.path.join(base, path)
        return path if os.path.isdir(path) else None

    def judge(self, words: list[Word], alone: bool = True) -> list[Verdict]:
        start = 0
        while start < len(words) and (words[start] in KEYWORDS or ASSIGNMENT.match(words[start])):
            start += 1
        env, words = words[:start], words[start:]
        if not words:
            assigned = [w for w in env if w not in KEYWORDS]
            if assigned:  # a bare assignment, exported or not
                self.gh_context_changed[0] = True
            if any(changes_git(w) for w in assigned):
                self.git_env_changed[0] = True
            return []
        return self.judge_command(words, env, self.cwd, alone, True)

    def judge_command(self, words: list[Word], env: list[Word], directory: str | None,
                      alone: bool, here: bool | None) -> list[Verdict]:
        """Judge `words`, run in `directory`; `here`: in this shell (None: may be either)."""
        name, args = os.path.basename(words[0]), words[1:]
        if name in WRAPPERS:
            return self.unwrap(words, env, directory, alone, here)
        if name == "function" and args:
            self.defines(args[0])
        # A `gh pr merge` checks its own words; a dynamic word elsewhere may hide `remote`.
        hides = any(a.dynamic for a in args) and subcommand(args)[:2] != ["pr", "merge"]
        if name in ENV_CHANGERS or words[0].dynamic or (name in ("git", "gh") and hides) or (
            name == "git" and {"remote", "config"} & set(args)
        ) or (name == "gh" and "set-default" in args):
            self.gh_context_changed[0] = True
        if (name in ("source", ".") or (words[0].dynamic and "/" not in words[0])
                or (name in DECLARERS and any(changes_git(a) for a in args))
                or (name == "alias" and any("=" in a for a in args))
                or (name == "set" and set_reads_assignments(args))
                or assigns_git(name, args)):
            self.git_env_changed[0] = True
        if name in MOVERS and here is False:
            return []  # an external `cd` (`env cd x`) moves only itself
        if name in MOVERS and (not alone or here is None):
            self.cwd = None  # bash runs it in a subshell, zsh runs a pipeline's last part here
        elif name in ("cd", "pushd"):
            targets = [a for a in args if a == "-" or not a.startswith("-")]
            self.cwd = self.resolve(self.cwd, targets[0] if targets else Word("~"))
        elif name == "popd":
            self.cwd = None
        elif name in SHELLS:
            for position, arg in enumerate(args[:-1]):
                if re.match(r"^-[a-z]*c$", arg):
                    shell = self.child()
                    shell.cwd = directory
                    return shell.run(parse(args[position + 1]))
        elif name == "eval":
            shell = self.child()
            shell.cwd = directory
            found = shell.run(parse(" ".join(args)))
            if here and alone:
                self.cwd = shell.cwd  # `eval 'cd x'` moves this shell
            elif here is None and shell.cwd != directory:
                self.cwd = None
            return found
        elif name == "git":
            hidden = self.git_env_changed[0] or any(
                ASSIGNMENT.match(w) and changes_git(w) for w in env)
            return self.judge_git(args, None if hidden else directory)
        elif name in JUDGES:
            if "checkout" in args and ("pr" in args or "mr" in args):
                self.switched[0] = True
            verdict = JUDGES[name](args)
            if verdict == MERGES_PR and name == "gh" and self.merge_allowed(args, env):
                return []
            return [verdict] if verdict else []
        return []

    def unwrap(self, words: list[Word], env: list[Word], directory: str | None,
               alone: bool, here: bool | None) -> list[Verdict]:
        """Judge the command a wrapper (`env`, `sudo`, `timeout`, ...) runs, where it runs it."""
        name, rest = os.path.basename(words[0]), list(words[1:])
        env = env + [words[0]]
        if words[0] not in SHELL_WRAPPERS:
            here = False  # a program (`/usr/bin/command`) runs in a child process
        elif words[0] == "time" and here:
            here = None  # bash's keyword, or /usr/bin/time when written `\time`: unknown
        if name == "find":
            return self.find_actions(rest, env, directory, alone)
        if name == "command" and rest and re.match(r"^-[pvV]*[vV]", rest[0]):
            return []  # `command -v` only looks the name up
        if name == "coproc":
            if len(rest) > 1 and rest[1] in KEYWORDS:
                rest = rest[1:]  # `coproc NAME { ...; }`
            shell = self.child()
            shell.cwd = directory
            found = shell.judge([w for w in env if ASSIGNMENT.match(w)] + rest)
            if rest and rest[0] in KEYWORDS:
                # The rest of the group is read as if it ran here, but runs in the
                # coprocess, where a `cd` in it moves.
                self.cwd = None
            return found
        if name in WRAPPER_OPTIONS:
            rest, directory, mode = self.options(rest, *WRAPPER_OPTIONS[name], directory)
            words_start = next((i for i, w in enumerate(rest) if not ASSIGNMENT.match(w)), None)
            if mode == "unreadable":
                return [ask(f"cannot tell what {name} -S runs")]
            if mode == "shell" and words_start is not None:
                # `sudo -s 'git push'`: the words are joined and run by a shell
                shell = self.child()
                shell.cwd = directory
                assigned = [w for w in env if ASSIGNMENT.match(w)]
                return shell.run(parse(" ".join(assigned + rest)))
            lead = rest[words_start] if words_start is not None else ""
            if re.search(r"\s", lead) and MENTIONS_TOOL.search(lead):
                return [ask(f"cannot tell what {name} runs")]  # `sudo 'git push'`
        runs = RUNS | MOVERS | ENV_CHANGERS | READERS if here is not False else RUNS
        at = next((i for i, w in enumerate(rest) if os.path.basename(w) in runs), None)
        prefix = rest if at is None else rest[:at]
        if any(os.path.basename(w) in ENV_CHANGERS or w.dynamic for w in prefix):
            self.gh_context_changed[0] = True  # `env $X`, `env 'GH_R'EPO=x`
        if at is None:
            return []
        if name in WRAPPER_OPTIONS and any(w.dynamic for w in prefix):
            directory = None  # may be an assignment such as GIT_DIR=
        command = rest[at:]
        if name == "xargs":
            command = command + [unknown_word()]  # more arguments arrive on standard input
        found = self.judge_command(command, env + prefix, directory, alone, here)
        if os.path.basename(command[0]) in TOOLS:
            # `timeout -s git 5 git push`: an option's value may have looked like the command
            for position in range(1, len(command)):
                if os.path.basename(command[position]) in RUNS:
                    found += self.judge_command(command[position:], env + prefix, directory,
                                                alone, here)
        return found

    def options(self, rest: list[Word], short: dict[str, str], long: dict[str, str],
                directory: str | None) -> tuple[list[Word], str | None, str]:
        """Read a wrapper's options (`env`, `sudo`, `doas`, `xargs`, `exec`).

        Returns what follows them, where the command runs, and "shell" when a shell
        runs it or "unreadable" when its words cannot be told.
        """
        mode = ""
        while rest and rest[0].startswith("-") and rest[0] != "-":
            arg = rest.pop(0)
            if arg == "--":
                break
            if arg.dynamic:
                directory = None  # `-$X` may be any option
            found: list[tuple[str, Word]] = []
            if arg.startswith("--"):
                name, equals, _ = arg[2:].partition("=")
                kind = long_option(name, long)
                if kind in TAKES_VALUE and not equals:
                    found.append((kind, rest.pop(0) if rest else Word("")))
                else:
                    found.append((kind, suffix(arg, 3 + len(name))))
            else:
                for position, letter in enumerate(arg[1:], start=1):
                    kind = short.get(letter, "flag")
                    if kind in TAKES_VALUE or kind == "optional":
                        tail = suffix(arg, position + 1)
                        if not tail and kind != "optional":
                            tail = rest.pop(0) if rest else Word("")
                        found.append((kind, tail))
                        break
                    found.append((kind, Word("")))
            for kind, value in found:
                if kind == "dir":
                    directory = self.resolve(directory, value)
                if kind in ("shell", "login"):
                    mode = "shell"
                if kind in ("login", "away=", "?") or (kind == "unset" and changes_git(value)):
                    directory = None
                elif kind == "split" and ("\\" in value or "$" in value):
                    mode = "unreadable"  # env -S has its own escapes (\_, \c) and ${VAR}
                elif kind == "split":  # `env -S 'words'` splits them into more arguments
                    rest = [w for command in parse(value) for w in command.words] + rest
        return rest, directory, mode

    def find_actions(self, args: list[Word], env: list[Word], directory: str | None,
                     alone: bool) -> list[Verdict]:
        """Judge each command `find` runs; `-execdir` runs it in directories found."""
        found: list[Verdict] = []
        for at, word in enumerate(args):
            if word not in FIND_ACTIONS or at + 1 >= len(args):
                continue
            end = next((i for i in range(at + 1, len(args)) if args[i] in (";", "+")), len(args))
            command = [unknown_word() if "{}" in w else w for w in args[at + 1:end]]
            if command:
                found += self.judge_command(command, env + args[:at + 1],
                                            directory if FIND_ACTIONS[word] else None,
                                            alone, False)
        return found

    def merge_allowed(self, args: list[Word], env: list[Word]) -> bool:
        """Whether this `gh pr merge` acts only on a repo in merge_allowed_repos.

        Anything that may change what gh reads turns the exception off: an
        assignment or wrapper before gh (GH_REPO, GIT_DIR, `env -C`), or an
        earlier export, source, eval, `git remote`/`config` or `gh repo set-default`.
        """
        allowed = self.config.merge_allowed
        if not allowed or self.gh_context_changed[0] or any(w not in KEYWORDS for w in env):
            return False
        readable, named = gh_pr_merge_target(args)
        if not readable:
            return False
        if named:
            return named in allowed
        if self.cwd is None:
            return False
        # gh picks one of the remotes; allow only when every one of them is listed.
        repo = Repo(self.cwd, [])
        # `gh repo set-default` marks one remote "base"; any other value names another repo.
        resolved = repo.query("config", "--get-regexp", r"^remote\..*\.gh-resolved$") or ""
        if any(line.split(" ", 1)[-1] != "base" for line in resolved.splitlines()):
            return False
        remotes = (repo.query("remote") or "").split()
        urls = [url for remote in remotes
                for url in (repo.query("remote", "get-url", "--all", remote) or "").splitlines()]
        return bool(urls) and all(url_repo(url) in allowed for url in urls)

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
            verdict = judge_push(args, Repo(directory, options), self.switched[0], self.config)
            return [verdict] if verdict else []
        if directory is None:
            self.gh_context_changed[0] = True  # an alias here cannot be read
        alias = Repo(directory, options).config(f"alias.{sub}") if directory else None
        if alias is None:
            return []
        shell = self.child()
        shell.cwd = directory
        if alias.startswith("!"):
            return shell.run(parse(" ".join([alias[1:], *args])))
        expanded = [c for command in parse(alias) for c in command.words]
        if {"remote", "config"} & set(expanded):
            self.gh_context_changed[0] = True
        if shell.depth > 8:
            return [ask("git alias expands too deeply to check")]
        return shell.judge_git([Word(o) for o in options] + expanded + args, directory)


DEFAULT_CONFIG = Config()


def evaluate(command: str, cwd: str, config: Config = DEFAULT_CONFIG) -> Verdict | None:
    """The strictest verdict on any part of `command`, or None for no opinion."""
    # gh reads GH_REPO and GH_HOST over the remotes; an export of either is not tracked.
    if re.search(r"\bGH_(REPO|HOST)\b", command) or {"GH_REPO", "GH_HOST"} & set(os.environ):
        config = config._replace(merge_allowed=frozenset())
    try:
        found = Shell(cwd, config).run(parse(command))
    except ParseError:
        if MENTIONS_TOOL.search(command):
            return ask("cannot read this command well enough to check it")
        return None
    for decision in ("deny", "ask"):
        for verdict in found:
            if verdict.decision == decision:
                return verdict
    return None


MIN_PYTHON = (3, 14)


class OldPython(Exception):
    pass


def main(stdin: TextIO, stdout: TextIO) -> int:
    command = ""
    try:
        event = json.load(stdin)
        if not isinstance(event, dict) or event.get("tool_name") != "Bash":
            return 0
        command = str(event["tool_input"]["command"])
        if sys.version_info < MIN_PYTHON:
            raise OldPython(f"Python {sys.version.split()[0]} is older than 3.14; "
                               "register the hook through ~/.claude/scripts/pyrun")
        config = load_config(Path.home() / ".claude" / "git-guard.json")
        verdict = evaluate(command, event.get("cwd") or os.getcwd(), config)
    except Exception as error:  # a crash would silently allow the command
        verdict = None
        if MENTIONS_TOOL.search(command):
            detail = str(error) if isinstance(error, OldPython) else type(error).__name__
            verdict = ask(f"could not check this command ({detail})")
    if verdict:
        json.dump({"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": verdict.decision,
            "permissionDecisionReason": f"git_guard: {verdict.reason}",
        }}, stdout)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.stdin, sys.stdout))
