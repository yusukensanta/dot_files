#!/usr/bin/env python3
"""Claude Code PostToolUse hook that lints a file right after Claude writes it.

Shell scripts go to shellcheck, zsh files to `zsh -n`, GitHub Actions
workflows to actionlint. Problems come back to Claude as a block reason next to
the tool result; a file that could not be checked (linter missing, timed out)
comes back as a note, so it is never reported as clean. Other files, and files
that pass, produce no output.
"""

# Needs Python 3.14+ (run it through claude/scripts/pyrun), but must still parse
# and start on 3.9, so that on an older Python main() reports "not linted"
# instead of crashing.
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import NamedTuple, TextIO

TIMEOUT = 30  # seconds per linter run
# The README registers the hook with a 60s timeout; a linter allowed longer
# would be killed with the hook and its "not linted" note lost.
MAX_TIMEOUT = 50
MAX_OUTPUT = 4000  # characters of linter output passed back to Claude
SH_SHELLS = {"sh", "bash", "dash", "ksh"}
ENV_ARG_OPTIONS = {"-u", "--unset", "-C", "--chdir"}  # env options that take an argument
ZSH_FILES = {".zshrc", ".zshenv", ".zprofile", ".zlogin", ".zlogout"}
SHELLCHECK = ["shellcheck", "-f", "gcc"]
# shellcheck findings kept: warning and error, plus these info-level codes.
# SC2086 (unquoted expansion) is the word-splitting bug; the rest of info and
# style is left to each repo's own shellcheck run.
SHELLCHECK_ALSO = {"SC2086"}
SHELLCHECK_LINE = re.compile(r":\d+:\d+: (error|warning|note|style): .*\[(SC\d+)\]$")


def interpreter(path: Path) -> str | None:
    """The shebang's interpreter name (`bash` for `#!/usr/bin/env -S bash -e`)."""
    try:
        with path.open("rb") as f:
            first = f.readline(256)
    except OSError:
        return None
    if not first.startswith(b"#!"):
        return None
    words = first[2:].decode("utf-8", "replace").split()
    if words and os.path.basename(words[0]) == "env":
        rest, words = words[1:], []
        while rest:
            w = rest.pop(0)
            if w in ENV_ARG_OPTIONS:
                rest = rest[1:]  # the option's argument
            elif not w.startswith("-") and "=" not in w:
                words = [w]
                break
    return os.path.basename(words[0]) if words else None


def linter_for(path: Path) -> list[str] | None:
    """The command that lints PATH, or None when no linter applies."""
    if path.suffix in (".yml", ".yaml") and path.parent.name == "workflows" \
            and path.parent.parent.name == ".github":
        return ["actionlint", "-oneline", "-no-color", str(path)]
    if path.suffix in (".sh", ".bash"):
        # shellcheck refuses zsh, so a zsh shebang wins over the extension
        if interpreter(path) == "zsh":
            return ["zsh", "-n", str(path)]
        return SHELLCHECK + [str(path)]
    if path.suffix == ".zsh" or path.name in ZSH_FILES:
        return ["zsh", "-n", str(path)]
    if path.suffix:
        return None
    shell = interpreter(path)
    if shell in SH_SHELLS:
        return SHELLCHECK + [str(path)]
    if shell == "zsh":
        return ["zsh", "-n", str(path)]
    return None


class Config(NamedTuple):
    """Per-machine settings from ~/.claude/lint-on-edit.json (never synced)."""

    skip: frozenset[str] = frozenset()  # linters not to run: shellcheck, zsh, actionlint
    shellcheck_also: frozenset[str] = frozenset()  # more codes kept on top of SHELLCHECK_ALSO
    timeout: float = TIMEOUT
    invalid: str = ""  # why the file was not used, when it was not


LINTERS = {"shellcheck", "zsh", "actionlint"}
CONFIG_KEYS = {"skip", "shellcheck_also", "timeout"}


def load_config(path: Path) -> Config:
    """Read PATH; a missing file means defaults, an invalid one defaults plus a reason."""
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return Config()
    except (OSError, ValueError) as e:
        return Config(invalid=f"unreadable ({e})")
    if not isinstance(data, dict):
        return Config(invalid="not a JSON object")
    # A misspelled key would silently do nothing, so the whole file is refused.
    unknown = set(data) - CONFIG_KEYS
    if unknown:
        return Config(invalid=f"unknown keys {sorted(unknown)}")
    skip = data.get("skip", [])
    also = data.get("shellcheck_also", [])
    timeout = data.get("timeout", TIMEOUT)
    if not (isinstance(skip, list) and all(isinstance(n, str) and n in LINTERS for n in skip)):
        return Config(invalid=f"skip must list some of {sorted(LINTERS)}")
    if not (isinstance(also, list)
            and all(isinstance(c, str) and re.fullmatch(r"SC\d+", c) for c in also)):
        return Config(invalid='shellcheck_also must list codes such as "SC2046"')
    if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) \
            or not 1 <= timeout <= MAX_TIMEOUT:
        return Config(invalid=f"timeout must be a number of seconds from 1 to {MAX_TIMEOUT}")
    return Config(frozenset(skip), frozenset(also), float(timeout))


def shellcheck_kept(output: str, also: frozenset[str] = frozenset()) -> str:
    """The lines of shellcheck's gcc output worth blocking on."""
    kept = []
    for line in output.splitlines():
        m = SHELLCHECK_LINE.search(line)
        if m is None or m.group(1) in ("error", "warning") or m.group(2) in SHELLCHECK_ALSO | also:
            kept.append(line)
    return "\n".join(kept)


def note(text: str) -> dict:
    return {"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": text}}


DEFAULT_CONFIG = Config()


def lint(path: Path, config: Config = DEFAULT_CONFIG) -> dict | None:
    """Run the linter for PATH; return the hook's JSON answer, or None for silence."""
    cmd = linter_for(path)
    if cmd is None or cmd[0] in config.skip:
        return None
    exe = shutil.which(cmd[0])
    if exe is None:
        return note(f"lint_on_edit: {cmd[0]} is not on PATH, so {path} was not linted. "
                    "Do not report it as lint-clean.")
    try:
        proc = subprocess.run([exe] + cmd[1:], cwd=str(path.parent), capture_output=True,
                              text=True, encoding="utf-8", errors="replace", timeout=config.timeout)
    except subprocess.TimeoutExpired:
        return note(f"lint_on_edit: {cmd[0]} timed out after {config.timeout:g}s on {path}, "
                    "so it was not linted.")
    except OSError as e:
        return note(f"lint_on_edit: could not run {exe} on {path}: {e}")
    if proc.returncode == 0:
        return None
    output = (proc.stdout + proc.stderr).strip()
    if cmd[0] == "shellcheck" and proc.returncode == 1 and output:
        output = shellcheck_kept(output, config.shellcheck_also)
        if not output:
            return None  # only findings below the kept level
    elif not output:
        return note(f"lint_on_edit: {exe} exited {proc.returncode} on {path} without output, "
                    "so it was not linted.")
    if len(output) > MAX_OUTPUT:
        output = output[:MAX_OUTPUT] + "\n... (output truncated)"
    return {"decision": "block",
            "reason": f"{' '.join([exe] + cmd[1:-1])} exited {proc.returncode} on {path}. "
                      f"Fix these before reporting the change as done:\n{output}"}


MIN_PYTHON = (3, 14)


def main(stdin: TextIO = sys.stdin, stdout: TextIO = sys.stdout) -> int:
    if sys.version_info < MIN_PYTHON:
        stdin.read()
        json.dump(note(f"lint_on_edit: Python {sys.version.split()[0]} is older than 3.14, so the "
                       "file was not linted. Register the hook through ~/.claude/scripts/pyrun."), stdout)
        stdout.write("\n")
        return 0
    try:
        event = json.load(stdin)
        raw = event["tool_input"]["file_path"]
    except (ValueError, KeyError, TypeError) as e:
        print(f"lint_on_edit: unreadable hook input: {e!r}", file=sys.stderr)
        return 1
    path = Path(raw)
    if not path.is_absolute():
        path = Path(event.get("cwd") or os.getcwd()) / path
    if not path.is_file():
        return 0
    try:
        config = load_config(Path.home() / ".claude" / "lint-on-edit.json")
    except Exception as e:  # a settings bug must not turn linting off
        config = Config(invalid=f"unusable ({e!r})")
    try:
        answer = lint(path, config)
    except Exception as e:  # never let a bug pass the file as clean
        answer = note(f"lint_on_edit: failed on {path}, so it was not linted: {e!r}")
    if config.invalid:
        warning = f"lint_on_edit: ~/.claude/lint-on-edit.json is {config.invalid}; defaults were used."
        answer = dict(answer or {})
        context = answer.get("hookSpecificOutput", {}).get("additionalContext")
        answer["hookSpecificOutput"] = note(f"{context}\n{warning}" if context else warning)["hookSpecificOutput"]
    if answer is not None:
        json.dump(answer, stdout)
        stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
