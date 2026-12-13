#!/usr/bin/env bash
# Tests for the global git hooks (.config/git/hooks) and the global
# gitignore (.config/git/ignore), run with real git and gitleaks in
# throwaway repos under a throwaway $HOME. Secrets are generated at run time,
# so this file holds none for gitleaks to find.
#
# Tests that need gitleaks are skipped when it is not installed, unless
# REQUIRE_GITLEAKS=1 (CI sets it), which makes a missing gitleaks a failure.
#
# Run: scripts/tests/test_git_hooks.sh
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GIT_SRC="$(cd "$TESTS_DIR/../../.config/git" && pwd)"

PASS=0
FAIL=0
ok() { echo "  ok - $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL - $1"; FAIL=$((FAIL + 1)); }

REAL_GIT="$(command -v git)"
REAL_GITLEAKS="$(command -v gitleaks || true)"

# need_gitleaks DESC: true when the test can run; otherwise reports a skip
# (or, with REQUIRE_GITLEAKS=1, a failure) and returns false.
need_gitleaks() {
    [[ -n "$REAL_GITLEAKS" ]] && return 0
    if [[ "${REQUIRE_GITLEAKS:-}" == 1 ]]; then
        fail "$1 (gitleaks not installed)"
    else
        ok "$1 (skipped: gitleaks not installed)"
    fi
    return 1
}

# A GitHub token-shaped string, new on every run.
fake_token() {
    local rand
    # Bounded input: tr must end on its own. Reading /dev/urandom directly,
    # it stops only on SIGPIPE, which GitHub's macOS runners ignore, so it
    # spun forever there. 4 KiB holds ~990 such characters on average.
    rand="$(head -c 4096 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' 2>/dev/null | head -c 36 || true)"
    printf 'ghp_%s' "$rand"
}

# setup: a fresh $W with
#   W/home/.config/git  the repo's config, ignore and hooks, as synced
#   W/bin               git, and a gitleaks that logs its arguments to
#                       W/gitleaks.log and runs the real one
#   W/nobin             git only (no gitleaks)
#   W/repo              a repo with one commit on main, remote "origin" = W/remote.git
setup() {
    # Stop here rather than run the setup with an empty W, in / or the caller's repo.
    W="$(mktemp -d "${TMPDIR:-/tmp}/git_hooks.XXXXXX")" && [[ -d "$W" ]] || { echo "mktemp failed" >&2; exit 1; }
    mkdir -p "$W/home/.config/git" "$W/bin" "$W/nobin"
    cp -R "$GIT_SRC/config" "$GIT_SRC/ignore" "$GIT_SRC/hooks" "$W/home/.config/git/"
    ln -s "$REAL_GIT" "$W/bin/git"
    ln -s "$REAL_GIT" "$W/nobin/git"
    if [[ -n "$REAL_GITLEAKS" ]]; then
        printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/gitleaks.log"\nexec "%s" "$@"\n' "$W" "$REAL_GITLEAKS" > "$W/bin/gitleaks"
        chmod +x "$W/bin/gitleaks"
    fi
    PATH_WITH="$W/bin:/usr/bin:/bin"
    PATH_WITHOUT="$W/nobin:/usr/bin:/bin"
    g init -q --bare "$W/remote.git"
    g init -q -b main "$W/repo"
    g -C "$W/repo" remote add origin "$W/remote.git"
    echo "hello" > "$W/repo/README"
    g -C "$W/repo" add README
    g -C "$W/repo" commit -q --no-verify -m init
    g -C "$W/repo" push -q --no-verify origin main 2>/dev/null
    : > "$W/gitleaks.log"
}
teardown() { rm -rf "$W"; }

# g ARGS...: git as a synced machine runs it, with gitleaks on PATH
# (P=without for none). Nothing of the caller's git setup leaks in.
g() {
    local path="$PATH_WITH"
    [[ "${P:-}" == without ]] && path="$PATH_WITHOUT"
    env -u XDG_CONFIG_HOME -u GIT_CONFIG_GLOBAL -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
        -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT \
        HOME="$W/home" PATH="$path" GIT_CONFIG_NOSYSTEM=1 GIT_PAGER=cat GIT_EDITOR=true \
        GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com \
        git "$@"
}

# repo_hook NAME [EXIT]: installs W/repo/.git/hooks/NAME, which records its
# arguments and standard input in W/NAME.ran and exits EXIT (default 0).
repo_hook() {
    printf '#!/bin/sh\n{ echo "args: $*"; cat; } > "%s/%s.ran"\nexit %s\n' "$W" "$1" "${2:-0}" > "$W/repo/.git/hooks/$1"
    chmod +x "$W/repo/.git/hooks/$1"
}

head_of() { g -C "$1" rev-parse "${2:-HEAD}"; }

test_pre_commit_clean_runs_repo_hook() {
    local desc="pre-commit: a clean commit is scanned with --pre-commit --staged, goes through, and the repo's own pre-commit runs after"
    need_gitleaks "$desc" || return
    setup; local good=true
    repo_hook pre-commit
    echo "more" >> "$W/repo/README"; g -C "$W/repo" add README
    g -C "$W/repo" commit -q -m clean >/dev/null 2>&1 || { good=false; echo "    clean commit was blocked"; }
    [[ "$(g -C "$W/repo" log -1 --format=%s)" == clean ]] || good=false
    grep -q -- 'git --pre-commit --staged --redact' "$W/gitleaks.log" || { good=false; echo "    gitleaks args: $(cat "$W/gitleaks.log")"; }
    [[ -f "$W/pre-commit.ran" ]] || { good=false; echo "    repo hook did not run"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_pre_commit_blocks_secret() {
    local desc="pre-commit: a staged secret blocks the commit, is reported redacted, and the repo's own hook is not run"
    need_gitleaks "$desc" || return
    setup; local good=true out before token
    repo_hook pre-commit
    token="$(fake_token)"
    before="$(head_of "$W/repo")"
    printf 'token = "%s"\n' "$token" > "$W/repo/app.cfg"; g -C "$W/repo" add app.cfg
    if out="$(g -C "$W/repo" commit -q -m leak 2>&1)"; then good=false; echo "    commit was not blocked"; fi
    [[ "$(head_of "$W/repo")" == "$before" ]] || good=false
    [[ "$out" == *"pre-commit blocked"* && "$out" == *REDACTED* ]] || { good=false; echo "    output: $out"; }
    [[ "$out" != *"$token"* ]] || { good=false; echo "    the secret was printed"; }
    [[ ! -f "$W/pre-commit.ran" ]] || { good=false; echo "    repo hook ran after a finding"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_pre_commit_repo_hook_failure_blocks() {
    local desc="pre-commit: the repo's own pre-commit still decides (its failure blocks the commit); a non-executable one is ignored, as git does"
    need_gitleaks "$desc" || return
    setup; local good=true before
    repo_hook pre-commit 1
    before="$(head_of "$W/repo")"
    echo "x" >> "$W/repo/README"; g -C "$W/repo" add README
    g -C "$W/repo" commit -q -m x >/dev/null 2>&1 && { good=false; echo "    failing repo hook did not block"; }
    [[ "$(head_of "$W/repo")" == "$before" ]] || good=false
    chmod -x "$W/repo/.git/hooks/pre-commit"; rm -f "$W/pre-commit.ran"
    g -C "$W/repo" commit -q -m x >/dev/null 2>&1 || { good=false; echo "    non-executable repo hook blocked"; }
    [[ ! -f "$W/pre-commit.ran" ]] || good=false
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_hooks_block_without_gitleaks() {
    local desc="without gitleaks: commit and push are blocked with install instructions; deleting a remote branch (nothing to scan) still works"
    setup; local good=true out before
    echo "x" >> "$W/repo/README"; g -C "$W/repo" add README
    before="$(head_of "$W/repo")"
    if out="$(P=without g -C "$W/repo" commit -q -m x 2>&1)"; then good=false; echo "    commit went through"; fi
    [[ "$out" == *"gitleaks is not installed"*"install_zsh_tools.sh"* ]] || { good=false; echo "    commit output: $out"; }
    [[ "$(head_of "$W/repo")" == "$before" ]] || good=false
    g -C "$W/repo" commit -q --no-verify -m x
    if out="$(P=without g -C "$W/repo" push -q origin main 2>&1)"; then good=false; echo "    push went through"; fi
    [[ "$out" == *"gitleaks is not installed"* ]] || { good=false; echo "    push output: $out"; }
    [[ "$(head_of "$W/remote.git" main)" != "$(head_of "$W/repo")" ]] || good=false
    g -C "$W/repo" push -q --no-verify origin main:refs/heads/gone 2>/dev/null
    P=without g -C "$W/repo" push -q origin :gone >/dev/null 2>&1 || { good=false; echo "    branch delete was blocked"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_pre_push_clean_runs_repo_hook() {
    local desc="pre-push: a clean push goes through, scans only commits the remote lacks, and the repo's pre-push gets git's arguments and ref lines"
    need_gitleaks "$desc" || return
    setup; local good=true old new
    repo_hook pre-push
    old="$(head_of "$W/repo")"
    echo "x" >> "$W/repo/README"; g -C "$W/repo" add README; g -C "$W/repo" commit -q --no-verify -m x
    new="$(head_of "$W/repo")"
    g -C "$W/repo" push -q origin main >/dev/null 2>&1 || { good=false; echo "    clean push blocked"; }
    [[ "$(head_of "$W/remote.git" main)" == "$new" ]] || good=false
    grep -qF -- "--log-opts=$old..$new" "$W/gitleaks.log" || { good=false; echo "    gitleaks args: $(cat "$W/gitleaks.log")"; }
    grep -qxF "args: origin $W/remote.git" "$W/pre-push.ran" \
        && grep -qxF "refs/heads/main $new refs/heads/main $old" "$W/pre-push.ran" \
        || { good=false; echo "    repo hook saw: $(cat "$W/pre-push.ran" 2>/dev/null)"; }
    # a new branch: everything the remote does not have
    : > "$W/gitleaks.log"
    g -C "$W/repo" push -q origin main:refs/heads/feature >/dev/null 2>&1 || { good=false; echo "    new branch push blocked"; }
    grep -qF -- "--log-opts=$new --not --remotes=origin" "$W/gitleaks.log" || { good=false; echo "    new branch args: $(cat "$W/gitleaks.log")"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_pre_push_blocks_secret() {
    local desc="pre-push: a commit with a secret blocks the push (redacted, repo hook not run); commits the remote already has are not scanned again"
    need_gitleaks "$desc" || return
    setup; local good=true out token
    repo_hook pre-push
    token="$(fake_token)"
    printf 'token = "%s"\n' "$token" > "$W/repo/app.cfg"; g -C "$W/repo" add app.cfg
    g -C "$W/repo" commit -q --no-verify -m leak
    if out="$(g -C "$W/repo" push -q origin main 2>&1)"; then good=false; echo "    push went through"; fi
    [[ "$out" == *"pre-push blocked"* && "$out" == *REDACTED* && "$out" != *"$token"* ]] || { good=false; echo "    output: $out"; }
    [[ "$(head_of "$W/remote.git" main)" != "$(head_of "$W/repo")" ]] || { good=false; echo "    remote got the commit"; }
    [[ ! -f "$W/pre-push.ran" ]] || { good=false; echo "    repo hook ran after a finding"; }
    # once the remote has it (pushed with --no-verify), a clean commit on top goes through
    g -C "$W/repo" push -q --no-verify origin main 2>/dev/null
    echo "x" >> "$W/repo/README"; g -C "$W/repo" add README; g -C "$W/repo" commit -q --no-verify -m x
    g -C "$W/repo" push -q origin main >/dev/null 2>&1 || { good=false; echo "    clean commit on top was blocked"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_pre_push_to_path_scans_history() {
    local desc="pre-push to a path (not a configured remote), even one with a space, scans the ref's history and blocks a secret"
    need_gitleaks "$desc" || return
    setup; local good=true out token
    g init -q --bare "$W/sp ace.git"
    token="$(fake_token)"
    printf 'token = "%s"\n' "$token" > "$W/repo/app.cfg"; g -C "$W/repo" add app.cfg
    g -C "$W/repo" commit -q --no-verify -m leak
    if out="$(g -C "$W/repo" push -q "$W/sp ace.git" main 2>&1)"; then good=false; echo "    push went through: $out"; fi
    [[ "$out" == *"pre-push blocked"* ]] || { good=false; echo "    output: $out"; }
    ! g -C "$W/sp ace.git" rev-parse -q --verify refs/heads/main >/dev/null || { good=false; echo "    the path got the commit"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_pre_push_blocks_unscannable_range() {
    local desc="pre-push blocks when git cannot list the commits to scan (gitleaks itself would report no leaks)"
    need_gitleaks "$desc" || return
    setup; local good=true out head
    # a local sha git does not have: gitleaks alone would say "no leaks"
    if out="$(printf 'refs/heads/main %s refs/heads/main %s\n' "2222222222222222222222222222222222222222" "0000000000000000000000000000000000000000" \
        | (cd "$W/repo" && HOME="$W/home" PATH="$PATH_WITH" "$W/home/.config/git/hooks/pre-push" origin "$W/remote.git" 2>&1))"; then
        good=false; echo "    exited 0: $out"
    fi
    [[ "$out" == *"could not list the commits"* ]] || { good=false; echo "    output: $out"; }
    head="$(head_of "$W/repo")"
    # remote sha unknown here, remote name with a space: the range git log is handed must still be valid
    out="$(printf 'refs/heads/main %s refs/heads/main %s\n' "$head" "1111111111111111111111111111111111111111" \
        | (cd "$W/repo" && HOME="$W/home" PATH="$PATH_WITH" "$W/home/.config/git/hooks/pre-push" "x y" "/x y" 2>&1))" \
        || { good=false; echo "    clean history blocked: $out"; }
    grep -qxF -- "git --log-opts=$head --redact --no-banner --verbose" "$W/gitleaks.log" || { good=false; echo "    args: $(cat "$W/gitleaks.log")"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_other_hooks_pass_through() {
    local desc="the other client-side hooks (commit-msg, post-checkout, ...) run the repo's own hook with its arguments; its failure still fails"
    setup; local good=true
    # commit-msg, called as git calls it (git commit --no-verify skips it, and
    # a plain commit would need gitleaks for pre-commit first)
    repo_hook commit-msg 1
    (cd "$W/repo" && HOME="$W/home" PATH="$PATH_WITHOUT" "$W/home/.config/git/hooks/commit-msg" .git/COMMIT_EDITMSG </dev/null) \
        && { good=false; echo "    failing repo commit-msg did not fail"; }
    grep -qxF "args: .git/COMMIT_EDITMSG" "$W/commit-msg.ran" 2>/dev/null || { good=false; echo "    commit-msg saw: $(cat "$W/commit-msg.ran" 2>/dev/null)"; }
    # post-checkout, through git itself
    repo_hook post-checkout
    P=without g -C "$W/repo" checkout -q -b other 2>/dev/null
    grep -q '^args: .* 1$' "$W/post-checkout.ran" 2>/dev/null || { good=false; echo "    post-checkout did not run via git"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_repo_hook_found_from_worktree() {
    local desc="a linked worktree runs the repo's own hook from the common git dir"
    need_gitleaks "$desc" || return
    setup; local good=true
    repo_hook pre-commit
    g -C "$W/repo" worktree add -q -b wt "$W/wt" 2>/dev/null
    echo "x" >> "$W/wt/README"; g -C "$W/wt" add README
    g -C "$W/wt" commit -q -m wt >/dev/null 2>&1 || { good=false; echo "    commit in worktree blocked"; }
    [[ -f "$W/pre-commit.ran" ]] || { good=false; echo "    repo hook did not run in the worktree"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_repo_hooks_dir_is_global_dir() {
    local desc="a repo whose hooks dir is the global hooks dir does not run the hook twice (no recursion)"
    need_gitleaks "$desc" || return
    setup; local good=true
    rm -rf "$W/repo/.git/hooks"
    ln -s "$W/home/.config/git/hooks" "$W/repo/.git/hooks"
    echo "x" >> "$W/repo/README"; g -C "$W/repo" add README
    g -C "$W/repo" commit -q -m x >/dev/null 2>&1 || { good=false; echo "    commit blocked"; }
    [[ "$(grep -c -- '--pre-commit' "$W/gitleaks.log")" == 1 ]] || { good=false; echo "    gitleaks ran $(grep -c -- '--pre-commit' "$W/gitleaks.log") times"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_global_ignore_patterns() {
    local desc="global gitignore: secret files are ignored in any repo, .env.example and ordinary files are not"
    setup; local good=true f
    for f in .env .env.local .env.production key.pem server.key cert.p12 id_rsa id_rsa.pub id_ed25519 \
        credentials.json sub/credentials.json terraform.tfstate terraform.tfstate.backup .aws/credentials; do
        g -C "$W/repo" check-ignore -q "$f" || { good=false; echo "    not ignored: $f"; }
    done
    for f in .env.example README main.tf keys.go credentials.yaml; do
        g -C "$W/repo" check-ignore -q "$f" && { good=false; echo "    ignored: $f"; }
    done
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

echo "== global git hooks and gitignore =="
test_pre_commit_clean_runs_repo_hook
test_pre_commit_blocks_secret
test_pre_commit_repo_hook_failure_blocks
test_hooks_block_without_gitleaks
test_pre_push_clean_runs_repo_hook
test_pre_push_blocks_secret
test_pre_push_to_path_scans_history
test_pre_push_blocks_unscannable_range
test_other_hooks_pass_through
test_repo_hook_found_from_worktree
test_repo_hooks_dir_is_global_dir
test_global_ignore_patterns

echo ""
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
