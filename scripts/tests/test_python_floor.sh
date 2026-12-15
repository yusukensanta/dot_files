#!/usr/bin/env bash
# Tests for the Python 3.14 floor: every Python file checks the version,
# claude/scripts/pyrun finds a new enough Python (fake interpreters on a
# throwaway PATH), and with an older Python the hooks fail closed and the
# other scripts stop with a clear message.
#
# The last part needs an older Python: set OLD_PYTHON (CI sets it to 3.9 and
# to macOS's /usr/bin/python3), or it is skipped. REQUIRE_OLD_PYTHON=1 makes a
# missing one a failure.
#
# Run: scripts/tests/test_python_floor.sh
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TESTS_DIR/../.." && pwd)"
PYRUN="$ROOT/claude/scripts/pyrun"

# The caller's own choice of Python must not leak into these runs.
unset DOTFILES_PYTHON MISE_DATA_DIR

PASS=0
FAIL=0
ok() { echo "  ok - $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL - $1"; FAIL=$((FAIL + 1)); }

# The tools pyrun itself uses, linked into a bin dir that holds no python.
BASE_BIN="$(mktemp -d)"
for tool in sh basename tr grep cat; do
    ln -s "$(command -v "$tool")" "$BASE_BIN/$tool"
done
trap 'rm -rf "$BASE_BIN"' EXIT

# fake_python DIR NAME OK: an interpreter that passes pyrun's version check
# when OK is 1, and otherwise prints what it was asked to run.
fake_python() {
    mkdir -p "$1"
    printf '#!/bin/sh\nif [ "$1" = "-c" ]; then exit %s; fi\necho "ran %s $*"\n' \
        "$([[ "$3" == 1 ]] && echo 0 || echo 1)" "$2" > "$1/$2"
    chmod 755 "$1/$2"
}

# pyrun_in HOME PATH [ARGS...]: run pyrun with that HOME and PATH, stdin empty.
pyrun_in() {
    local home="$1" path="$2"; shift 2
    HOME="$home" PATH="$path" DOTFILES_PYTHON="${DOTFILES_PYTHON-}" "$PYRUN" "$@" < /dev/null 2>&1
}

test_every_python_file_checks_the_version() {
    local desc="every tracked .py file checks for Python 3.14 before it runs" f missing=()
    while IFS= read -r f; do
        grep -qE 'version_info < (\(3, 14\)|MIN_PYTHON)' "$ROOT/$f" || missing+=("$f")
    done < <(git -C "$ROOT" ls-files '*.py')
    grep -q 'MIN_PYTHON = (3, 14)' "$ROOT/claude/hooks/git_guard.py" "$ROOT/claude/hooks/lint_on_edit.py" \
        || missing+=("MIN_PYTHON in the hooks")
    grep -q '^MIN_MINOR=14$' "$PYRUN" || missing+=("pyrun MIN_MINOR")
    if [[ ${#missing[@]} -eq 0 ]]; then ok "$desc"; else fail "$desc: ${missing[*]}"; fi
}

test_pyrun_picks_a_new_enough_python() {
    local desc="pyrun: an old python3 is passed over for python3.NN, newest first; a good python3 wins" work out good=true
    work="$(mktemp -d)"
    fake_python "$work/a" python3 0
    fake_python "$work/a" python3.14 1
    fake_python "$work/a" python3.15 1
    out="$(pyrun_in "$work/home" "$work/a:$BASE_BIN" script.py x)"
    [[ "$out" == "ran python3.15 script.py x" ]] || { good=false; echo "    newest: $out"; }
    fake_python "$work/b" python3 1
    out="$(pyrun_in "$work/home" "$work/b:$work/a:$BASE_BIN" -I script.py)"
    [[ "$out" == "ran python3 -I script.py" ]] || { good=false; echo "    python3 first: $out"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_pyrun_looks_outside_path() {
    local desc="pyrun: finds mise's shim and uv's ~/.local/bin/python3.NN when PATH has neither" work out good=true
    work="$(mktemp -d)"
    fake_python "$work/home/.local/bin" python3.14 1
    out="$(pyrun_in "$work/home" "$BASE_BIN" s.py)"
    [[ "$out" == "ran python3.14 s.py" ]] || { good=false; echo "    uv: $out"; }
    fake_python "$work/home/.local/share/mise/shims" python3 1
    out="$(pyrun_in "$work/home" "$BASE_BIN" s.py)"
    [[ "$out" == "ran python3 s.py" ]] || { good=false; echo "    mise shim first: $out"; }
    fake_python "$work/mise/shims" python3 1
    out="$(MISE_DATA_DIR="$work/mise" pyrun_in "$work/empty" "$BASE_BIN" s.py)"
    [[ "$out" == "ran python3 s.py" ]] || { good=false; echo "    MISE_DATA_DIR: $out"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_pyrun_dotfiles_python_override() {
    local desc="pyrun: DOTFILES_PYTHON is used alone; an old one is an error that names it" work out rc good=true
    work="$(mktemp -d)"
    fake_python "$work/a" python3.15 1
    fake_python "$work/pinned" py 1
    out="$(DOTFILES_PYTHON="$work/pinned/py" pyrun_in "$work/home" "$work/a:$BASE_BIN" s.py)"
    [[ "$out" == "ran py s.py" ]] || { good=false; echo "    override: $out"; }
    fake_python "$work/old" py 0
    out="$(DOTFILES_PYTHON="$work/old/py" pyrun_in "$work/home" "$work/a:$BASE_BIN" s.py)"; rc=$?
    [[ $rc -eq 1 && "$out" == *"DOTFILES_PYTHON ($work/old/py) is not Python 3.14"* ]] || { good=false; echo "    old override ($rc): $out"; }
    # a control character in the path must not break the hook's JSON
    out="$(echo '{"tool_input":{"command":"git push"}}' | DOTFILES_PYTHON="$work/old/py$(printf '\t')x" HOME="$work/home" PATH="$BASE_BIN" "$PYRUN" --hook PreToolUse g.py)"
    printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "ask"' >/dev/null || { good=false; echo "    control character: $out"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_pyrun_without_python() {
    local desc="pyrun without a new enough Python: exit 1 with a message; hooks fail closed (PreToolUse asks on git/gh/glab/az only, PostToolUse notes)" work out rc good=true
    work="$(mktemp -d)"
    fake_python "$work/a" python3 0
    out="$(pyrun_in "$work/home" "$work/a:$BASE_BIN" /x/hagent.py clean)"; rc=$?
    [[ $rc -eq 1 && "$out" == *"hagent needs Python 3.14 or newer"* ]] || { good=false; echo "    plain ($rc): $out"; }
    local cmd
    for cmd in "git push origin main" "cd x && gh pr merge 1" "az repos pr update" 'cd x\ngit push -f' 'x\tglab mr merge 1' 'echo \"git\"'; do
        out="$(printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$cmd" \
            | HOME="$work/home" PATH="$work/a:$BASE_BIN" "$PYRUN" --hook PreToolUse /h/git_guard.py)"; rc=$?
        [[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "ask"
            and (.hookSpecificOutput.permissionDecisionReason | test("git_guard: no Python 3.14"))' >/dev/null \
            || { good=false; echo "    PreToolUse '$cmd' ($rc): $out"; }
    done
    for cmd in "ls -la" "echo legit" "digest x" 'cat a\nb'; do
        out="$(printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$cmd" \
            | HOME="$work/home" PATH="$work/a:$BASE_BIN" "$PYRUN" --hook PreToolUse /h/git_guard.py)"; rc=$?
        [[ $rc -eq 0 && -z "$out" ]] || { good=false; echo "    PreToolUse '$cmd' should pass ($rc): $out"; }
    done
    out="$(echo '{}' | HOME="$work/home" PATH="$work/a:$BASE_BIN" "$PYRUN" --hook PostToolUse /h/lint_on_edit.py)"; rc=$?
    [[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.hookSpecificOutput.hookEventName == "PostToolUse"
        and (.hookSpecificOutput.additionalContext | test("not checked"))' >/dev/null \
        || { good=false; echo "    PostToolUse ($rc): $out"; }
    out="$(pyrun_in "$work/home" "$BASE_BIN" --hook)"; rc=$?
    [[ $rc -eq 2 ]] || { good=false; echo "    --hook without event ($rc): $out"; }
    out="$(pyrun_in "$work/home" "$BASE_BIN")"; rc=$?
    [[ $rc -eq 2 && "$out" == usage:* ]] || { good=false; echo "    no script ($rc): $out"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_pyrun_runs_a_real_script() {
    local desc="pyrun runs a real script with the machine's Python 3.14+" out
    if ! out="$("$PYRUN" "$ROOT/claude/scripts/hagent.py" --help 2>&1)"; then
        if [[ "$out" == *"needs Python 3.14"* ]]; then ok "$desc (skipped: no Python 3.14+ here)"; return; fi
        fail "$desc: $out"; return
    fi
    if [[ "$out" == *"usage:"* ]]; then ok "$desc"; else fail "$desc: $out"; fi
}

test_old_python_is_refused() {
    local desc="an older Python: hooks ask or note instead of failing open; scripts and tests stop with a message"
    local py="${OLD_PYTHON:-}" out rc good=true work f
    if [[ -z "$py" ]]; then
        if [[ "${REQUIRE_OLD_PYTHON:-}" == 1 ]]; then fail "$desc (OLD_PYTHON not set)"; else ok "$desc (skipped: OLD_PYTHON not set)"; fi
        return
    fi
    if "$py" -c 'import sys; sys.exit(sys.version_info >= (3, 14))'; then :; else
        fail "$desc ($py is not older than 3.14)"; return
    fi
    work="$(mktemp -d)"
    out="$(echo '{"tool_name":"Bash","tool_input":{"command":"git push origin main"},"cwd":"/"}' \
        | HOME="$work" "$py" "$ROOT/claude/hooks/git_guard.py")"; rc=$?
    [[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "ask"
        and (.hookSpecificOutput.permissionDecisionReason | test("older than 3.14"))' >/dev/null \
        || { good=false; echo "    git_guard ($rc): $out"; }
    out="$(echo '{"tool_name":"Bash","tool_input":{"command":"ls"}}' | HOME="$work" "$py" "$ROOT/claude/hooks/git_guard.py")"; rc=$?
    [[ $rc -eq 0 && -z "$out" ]] || { good=false; echo "    git_guard on ls ($rc): $out"; }
    printf 'echo hi\n' > "$work/a.sh"
    out="$(printf '{"tool_input":{"file_path":"%s"}}' "$work/a.sh" | HOME="$work" "$py" "$ROOT/claude/hooks/lint_on_edit.py")"; rc=$?
    [[ $rc -eq 0 ]] && printf '%s' "$out" | jq -e '.hookSpecificOutput.additionalContext | test("older than 3.14")' >/dev/null \
        || { good=false; echo "    lint_on_edit ($rc): $out"; }
    for f in claude/scripts/hagent.py claude/scripts/usage_report.py scripts/tests/zsh_pty_check.py \
        scripts/tests/test_hagent.py scripts/tests/test_git_guard.py scripts/tests/test_lint_on_edit.py \
        scripts/tests/test_usage_report.py; do
        out="$(HOME="$work" "$py" "$ROOT/$f" --help 2>&1 < /dev/null)"; rc=$?
        [[ $rc -ne 0 && "$out" == *"Python 3.14 or newer"* ]] || { good=false; echo "    $f ($rc): $out"; }
    done
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

echo "Python floor tests"
test_every_python_file_checks_the_version
test_pyrun_picks_a_new_enough_python
test_pyrun_looks_outside_path
test_pyrun_dotfiles_python_override
test_pyrun_without_python
test_pyrun_runs_a_real_script
test_old_python_is_refused

echo ""
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
