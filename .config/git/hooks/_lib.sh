#!/usr/bin/env bash
# shellcheck disable=SC2154  # HOOK_NAME is set by the sourcing hook
# Shared by the global hooks in this directory (core.hooksPath in
# ~/.config/git/config). Sourced, not run: git only runs files named after a
# hook, so it never starts this one itself. The sourcing hook sets HOOK_NAME.

# require_gitleaks: fails with instructions when gitleaks is missing. The
# hooks block rather than let a commit or push through unscanned.
require_gitleaks() {
    command -v gitleaks >/dev/null 2>&1 && return 0
    echo "✗ gitleaks is not installed, so this $HOOK_NAME could not be scanned for secrets and is blocked." >&2
    echo "  Install it with dot_files' scripts/install_zsh_tools.sh (or: brew install gitleaks)," >&2
    echo "  or skip every hook once with --no-verify." >&2
    return 1
}

# blocked WHAT: the message after gitleaks reported findings (or failed).
blocked() {
    echo "✗ gitleaks found possible secrets in $1 (or could not scan); $HOOK_NAME blocked." >&2
    echo "  Findings are listed above with the secret redacted. For a false positive, add" >&2
    echo "  a 'gitleaks:allow' comment on the line (or, in a repo whose own gitleaks files" >&2
    echo "  you trust, list its fingerprint in .gitleaksignore; see run_gitleaks);" >&2
    echo "  to skip every hook once, use --no-verify." >&2
}

# run_gitleaks ARGS...: runs `gitleaks git ARGS... --redact --no-banner
# --verbose` on this repository and returns its status.
#
# The scanned repository does not get a say in how it is scanned:
#   - gitleaks would read the repo's .gitleaks.toml (which can allowlist any
#     path or turn rules off) and its .gitleaksignore (which can list any
#     finding). It always reads both from the directory it is told to scan,
#     whatever --config or --gitleaks-ignore-path say, so it is pointed at an
#     empty directory instead, with GIT_DIR naming the real repository; it
#     then uses its built-in rules. One line says when such files are there.
#   - .gitattributes can mark any file binary or -diff, and gitleaks skips
#     binary diffs. GIT_ATTR_SOURCE (git 2.42+; older git ignores it) makes
#     git read attributes from the empty tree instead.
# 'gitleaks:allow' comments on the line itself keep working.
# A repo whose gitleaks files you trust opts back in to them, locally (git
# config is never committed, so a clone cannot do this for itself):
#   git config dotfiles.gitleaksRepoConfig true
_gitleaks_notice_shown=false
run_gitleaks() {
    local empty_tree top gitdir neutral index f found="" status
    empty_tree="$(git hash-object -t tree /dev/null)" || return 1
    if [[ "$(git config --type=bool --get dotfiles.gitleaksRepoConfig 2>/dev/null)" == true ]]; then
        GIT_ATTR_SOURCE="$empty_tree" gitleaks git "$@" --redact --no-banner --verbose
        return
    fi
    top="$(git rev-parse --show-toplevel 2>/dev/null)" || top="$PWD"
    for f in .gitleaks.toml .gitleaksignore; do
        [[ -e "$top/$f" ]] && found="$found $f"
    done
    if [[ -n "$found" ]] && ! $_gitleaks_notice_shown; then
        echo "ℹ gitleaks: built-in rules only, this repo's$found not used (to use: git config dotfiles.gitleaksRepoConfig true)" >&2
        _gitleaks_notice_shown=true
    fi
    gitdir="$(git rev-parse --absolute-git-dir)" || return 1
    # git can hand a hook a relative GIT_INDEX_FILE (git commit -a, or with
    # paths, uses a temporary index); it must survive the cd below.
    index="${GIT_INDEX_FILE:-}"
    [[ -n "$index" && "$index" != /* ]] && index="$PWD/$index"
    neutral="$(mktemp -d "${TMPDIR:-/tmp}/gitleaks-hook.XXXXXX")" || return 1
    (
        cd "$neutral" || exit 1
        export GIT_DIR="$gitdir" GIT_WORK_TREE="$neutral" GIT_ATTR_SOURCE="$empty_tree"
        [[ -n "$index" ]] && export GIT_INDEX_FILE="$index"
        exec gitleaks git "$@" --redact --no-banner --verbose "$neutral"
    )
    status=$?
    rm -rf "$neutral"
    return "$status"
}

# run_repo_hook ARGS...: runs the repository's own hooks/$HOOK_NAME, if it
# has an executable one, with the same arguments and standard input, and
# returns its status. A global core.hooksPath makes git ignore per-repo
# hooks, so without this they would silently stop running. Hooks live in the
# common git dir, which all worktrees share.
run_repo_hook() {
    local common hook here
    # No repository to find is no hook to run: git init and git clone run
    # reference-transaction before the new repository is complete, and a
    # failure there would abort them.
    common="$(git rev-parse --git-common-dir 2>/dev/null)" || return 0
    hook="$common/hooks/$HOOK_NAME"
    [[ -f "$hook" && -x "$hook" ]] || return 0
    # A repo whose hooks dir is this directory (a symlink, say) would start
    # this hook again, forever.
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
    [[ "$(cd "$(dirname "$hook")" && pwd -P)" == "$here" ]] && return 0
    "$hook" "$@"
}
