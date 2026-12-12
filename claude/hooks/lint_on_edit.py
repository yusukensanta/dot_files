#!/usr/bin/env python3
"""Claude Code PostToolUse hook that lints a file right after Claude writes it.

Shell scripts go to shellcheck, zsh files to `zsh -n`, GitHub Actions
workflows to actionlint. Problems come back to Claude as a block reason next to
the tool result; a file that could not be checked (linter missing, timed out)
comes back as a note, so it is never reported as clean. Other files, and files
that pass, produce no output.
"""

# Kept to Python 3.9 like git_guard.py, so one python3 runs both hooks.
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import List, Optional, TextIO

TIMEOUT = 30  # seconds per linter run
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


def interpreter(path: Path) -> Optional[str]:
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


def linter_for(path: Path) -> Optional[List[str]]:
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


def shellcheck_kept(output: str) -> str:
    """The lines of shellcheck's gcc output worth blocking on."""
    kept = []
    for line in output.splitlines():
        m = SHELLCHECK_LINE.search(line)
        if m is None or m.group(1) in ("error", "warning") or m.group(2) in SHELLCHECK_ALSO:
            kept.append(line)
    return "\n".join(kept)


def note(text: str) -> dict:
    return {"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": text}}


def lint(path: Path) -> Optional[dict]:
    """Run the linter for PATH; return the hook's JSON answer, or None for silence."""
    cmd = linter_for(path)
    if cmd is None:
        return None
    exe = shutil.which(cmd[0])
    if exe is None:
        return note(f"lint_on_edit: {cmd[0]} is not on PATH, so {path} was not linted. "
                    "Do not report it as lint-clean.")
    try:
        proc = subprocess.run([exe] + cmd[1:], cwd=str(path.parent), capture_output=True,
                              text=True, encoding="utf-8", errors="replace", timeout=TIMEOUT)
    except subprocess.TimeoutExpired:
        return note(f"lint_on_edit: {cmd[0]} timed out after {TIMEOUT}s on {path}, "
                    "so it was not linted.")
    except OSError as e:
        return note(f"lint_on_edit: could not run {exe} on {path}: {e}")
    if proc.returncode == 0:
        return None
    output = (proc.stdout + proc.stderr).strip()
    if cmd[0] == "shellcheck" and proc.returncode == 1 and output:
        output = shellcheck_kept(output)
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


def main(stdin: TextIO = sys.stdin, stdout: TextIO = sys.stdout) -> int:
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
        answer = lint(path)
    except Exception as e:  # never let a bug pass the file as clean
        answer = note(f"lint_on_edit: failed on {path}, so it was not linted: {e!r}")
    if answer is not None:
        json.dump(answer, stdout)
        stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
