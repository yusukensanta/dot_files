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
    echo "  its fingerprint to .gitleaksignore or a 'gitleaks:allow' comment on the line;" >&2
    echo "  to skip every hook once, use --no-verify." >&2
}

# run_repo_hook ARGS...: runs the repository's own hooks/$HOOK_NAME, if it
# has an executable one, with the same arguments and standard input, and
# returns its status. A global core.hooksPath makes git ignore per-repo
# hooks, so without this they would silently stop running. Hooks live in the
# common git dir, which all worktrees share.
run_repo_hook() {
    local common hook here
    common="$(git rev-parse --git-common-dir)" || return 1
    hook="$common/hooks/$HOOK_NAME"
    [[ -f "$hook" && -x "$hook" ]] || return 0
    # A repo whose hooks dir is this directory (a symlink, say) would start
    # this hook again, forever.
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
    [[ "$(cd "$(dirname "$hook")" && pwd -P)" == "$here" ]] && return 0
    "$hook" "$@"
}
