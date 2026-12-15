#!/usr/bin/env bash
# shellcheck disable=SC1090,SC1091,SC2030,SC2031,SC2016,SC2153
# SC1091: sync_to_host.sh is a sibling file, not a real "unfollowable" path.
# SC2016: grep patterns deliberately contain a literal `$` (searching script text).
# SC2153: FAILURES is set by the sourced script under test, not a typo of `failures`.
# SC2030/2031: PATH/HOME are deliberately scoped to each test's subshell so
# tests can't leak env changes into each other or the real $HOME.
#
# Tests for scripts/sync_to_host.sh and scripts/sync_here.sh, focused on the
# behavior fixed in response to issue #1:
#   1. openrsync's --backup + --backup-dir combo silently disabling --delete
#      is worked around (RSYNC_IS_OPENRSYNC + manual_backup_if_openrsync)
#   2. the empty-array-under-`set -u` crash on bash 3.2 (BACKUP_OPTS/extra_opts)
#      is worked around by the ${arr[@]+"${arr[@]}"} guard
#
# Run: scripts/tests/test_sync_scripts.sh
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"

# A full sync_to_host.sh run deletes caches under these (clear_stale_caches).
# Tests give it a throwaway $HOME; unset, these follow that $HOME instead of
# pointing at the real ~/.cache, ~/.local/share and sheldon's real lock.
unset XDG_CACHE_HOME XDG_DATA_HOME SHELDON_DATA_DIR

PASS=0
FAIL=0

ok() { echo "  ok - $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL - $1"; FAIL=$((FAIL + 1)); }
# macOS has shasum but no sha256sum (unless GNU coreutils is on PATH).
sha256_of() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

# A fake `rsync` that behaves like real openrsync: with --backup and
# --backup-dir both present it does nothing (no delete, no backup, exit 0);
# otherwise it forwards to the system's real rsync so --delete etc. still
# actually run against the fixture dirs.
make_fake_openrsync() {
    local bin_dir="$1"
    mkdir -p "$bin_dir"
    cat > "$bin_dir/rsync" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "--version" ]]; then
    echo "openrsync: protocol version 29"
    echo "rsync version 2.6.9 compatible"
    exit 0
fi
has_backup=false
has_backup_dir=false
for a in "$@"; do
    [[ "$a" == "--backup" ]] && has_backup=true
    [[ "$a" == --backup-dir=* ]] && has_backup_dir=true
done
if $has_backup && $has_backup_dir; then
    # Reproduces the real bug: silently do nothing.
    exit 0
fi
exec /usr/bin/rsync "$@"
EOF
    chmod +x "$bin_dir/rsync"
}

test_openrsync_detection_and_delete_still_works() {
    local desc="sync_directory converges dest under fake openrsync (--delete keeps working)"
    local work; work="$(mktemp -d)"
    local fakebin="$work/bin"
    make_fake_openrsync "$fakebin"

    mkdir -p "$work/src" "$work/dest"
    echo new > "$work/src/keep.txt"
    echo old > "$work/dest/keep.txt"
    echo stale > "$work/dest/stale.txt"

    (
        export PATH="$fakebin:$PATH"
        export HOME="$work/home"
        mkdir -p "$HOME"
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_to_host.sh --yes >/dev/null
        sync_directory "$work/src" "$work/dest" "test"
    )

    if [[ -f "$work/dest/keep.txt" && ! -f "$work/dest/stale.txt" ]]; then
        ok "$desc"
    else
        fail "$desc (dest contents: $(find "$work/dest" -maxdepth 1 -mindepth 1 -printf '%f ' 2>/dev/null))"
    fi
    rm -rf "$work"
}

test_manual_backup_runs_under_openrsync() {
    local desc="manual_backup_if_openrsync copies the pre-sync file when RSYNC_IS_OPENRSYNC is true"
    local work; work="$(mktemp -d)"
    local fakebin="$work/bin"
    make_fake_openrsync "$fakebin"

    mkdir -p "$work/dest_dir"
    echo original > "$work/dest_dir/file.txt"

    (
        export PATH="$fakebin:$PATH"
        export HOME="$work/home"
        mkdir -p "$HOME"
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_to_host.sh --yes >/dev/null
        BACKUP_ROOT="$work/backup"
        manual_backup_if_openrsync "$work/dest_dir" "mydesc"
    )

    if [[ -f "$work/backup/mydesc/file.txt" ]] && grep -q original "$work/backup/mydesc/file.txt"; then
        ok "$desc"
    else
        fail "$desc (backup tree: $(find "$work/backup" 2>/dev/null | tr '\n' ' '))"
    fi
    rm -rf "$work"
}

test_backup_opts_skips_combo_under_openrsync() {
    local desc="backup_opts_for returns no --backup/--backup-dir when RSYNC_IS_OPENRSYNC is true"
    local work; work="$(mktemp -d)"
    local fakebin="$work/bin"
    make_fake_openrsync "$fakebin"

    local result
    result="$(
        export PATH="$fakebin:$PATH"
        export HOME="$work/home"
        mkdir -p "$HOME"
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_to_host.sh --yes >/dev/null
        # shellcheck disable=SC2034  # read by backup_opts_for, sourced above
        BACKUP_ROOT="$work/backup"
        backup_opts_for "x"
        echo "${#BACKUP_OPTS[@]}"
    )"

    if [[ "$result" == "0" ]]; then
        ok "$desc"
    else
        fail "$desc (BACKUP_OPTS had $result elements, expected 0)"
    fi
    rm -rf "$work"
}

test_backup_opts_still_set_under_gnu_rsync() {
    local desc="backup_opts_for still sets --backup/--backup-dir on real GNU rsync, with --delete-after (backing up deletions and overwrites at once races on the backup dirs)"
    local work; work="$(mktemp -d)"

    local result
    result="$(
        export HOME="$work/home"
        mkdir -p "$HOME"
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_to_host.sh --yes >/dev/null
        # shellcheck disable=SC2034  # read by backup_opts_for, sourced above
        BACKUP_ROOT="$work/backup"
        # As if rsync were GNU rsync (macOS ships openrsync).
        # shellcheck disable=SC2034  # read by backup_opts_for
        RSYNC_IS_OPENRSYNC=false
        backup_opts_for "x"
        echo "${BACKUP_OPTS[*]-}"
    )"

    if [[ "$result" == "--backup --backup-dir=$work/backup/x --delete-after" ]]; then
        ok "$desc"
    else
        fail "$desc (BACKUP_OPTS: $result)"
    fi
    rm -rf "$work"
}

# This is the actual bash-3.2 failure mode from issue #2, reproduced with the
# same guarded-expansion idiom the fix uses — verifies the idiom itself
# behaves correctly for both empty and non-empty arrays under `set -u`,
# independent of which bash version runs the test.
test_guarded_empty_array_expansion() {
    local desc="\${arr[@]+\"\${arr[@]}\"} guard: empty array expands to zero args under set -u"
    local out
    out="$(bash -c '
        set -uo pipefail
        arr=()
        f() { echo "argc=$#"; }
        f ${arr[@]+"${arr[@]}"}
    ' 2>&1)"
    if [[ "$out" == "argc=0" ]]; then
        ok "$desc"
    else
        fail "$desc (got: $out)"
    fi
}

test_guarded_nonempty_array_expansion() {
    local desc="\${arr[@]+\"\${arr[@]}\"} guard: non-empty array elements pass through intact"
    local out
    out="$(bash -c '
        set -uo pipefail
        arr=(--exclude=local.d --foo)
        f() { printf "%s|" "$@"; }
        f ${arr[@]+"${arr[@]}"}
    ' 2>&1)"
    if [[ "$out" == "--exclude=local.d|--foo|" ]]; then
        ok "$desc"
    else
        fail "$desc (got: $out)"
    fi
}

test_plain_expansion_would_have_failed() {
    local desc="sanity check: the OLD unguarded \"\${arr[@]}\" form is what issue #2 reported failing"
    # Not run under our own bash (5.x doesn't reproduce the bash-3.2 bug), so
    # this documents the regression rather than asserting current-bash
    # behavior. Real coverage is the two guarded-expansion tests above.
    ok "$desc (documented; bash 3.2-specific, not reproducible on bash ${BASH_VERSINFO[0]})"
}

test_nvim_local_hook_exists() {
    local desc="nvim init.lua requires the host-local override via pcall"
    if grep -q 'pcall(require, "local")' "$SCRIPTS_DIR/../.config/nvim/init.lua"; then
        ok "$desc"
    else
        fail "$desc"
    fi
}

test_nvim_local_dir_gitignored() {
    local desc=".gitignore excludes nvim lua/local contents but keeps .gitkeep"
    local gi="$SCRIPTS_DIR/../.gitignore"
    if grep -q '^\.config/nvim/lua/local/\*$' "$gi" && grep -q '^!\.config/nvim/lua/local/\.gitkeep$' "$gi"; then
        ok "$desc"
    else
        fail "$desc"
    fi
}

test_sync_scripts_exclude_nvim_local() {
    local desc="host-specific dirs (nvim lua/local, zsh local.d) are excluded, and both sync scripts use that rule"
    local lib="$SCRIPTS_DIR/lib/sync_common.sh" good=true
    [[ "$(source "$lib"; target_dir_exclude nvim)" == "--exclude=lua/local" ]] || good=false
    [[ "$(source "$lib"; target_dir_exclude zsh)" == "--exclude=local.d" ]] || good=false
    [[ -z "$(source "$lib"; target_dir_exclude starship)" ]] || good=false
    grep -q 'target_dir_exclude "\$dir"' "$SCRIPTS_DIR/sync_to_host.sh" || good=false
    grep -q 'target_dir_exclude "\$dir"' "$SCRIPTS_DIR/sync_here.sh" || good=false
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_sync_common_args_and_confirm() {
    local desc="sync_common: parse_sync_args sets flags and rejects unknown options; confirm_sync skips on --yes/--dry-run"
    local lib="$SCRIPTS_DIR/lib/sync_common.sh" good=true
    [[ "$(source "$lib"; parse_sync_args --dry-run -y; echo "$DRY_RUN $ASSUME_YES")" == "true true" ]] || good=false
    [[ "$(source "$lib"; parse_sync_args; echo "$DRY_RUN $ASSUME_YES")" == "false false" ]] || good=false
    ( source "$lib"; parse_sync_args --bogus ) >/dev/null 2>&1 && good=false
    [[ -z "$(source "$lib"; parse_sync_args --yes; confirm_sync "x" "y")" ]] || good=false
    [[ -z "$(source "$lib"; parse_sync_args --dry-run; confirm_sync "x" "y")" ]] || good=false
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_starship_command_timeout() {
    local desc="starship.toml sets a command_timeout above the 500ms default"
    local toml="$SCRIPTS_DIR/../.config/starship.toml"
    local val
    val="$(grep -m1 '^command_timeout' "$toml" | grep -oE '[0-9]+')"
    if [[ -n "$val" && "$val" -gt 500 ]]; then
        ok "$desc ($val ms)"
    else
        fail "$desc (found: '${val:-none}')"
    fi
}

test_brew_prefix_checks_binary_not_dir() {
    local desc="00-env.zsh's brew-prefix loop checks for the brew binary, not just the bin dir"
    local f="$SCRIPTS_DIR/../.config/zsh/00-env.zsh"
    # `-d "$brew_prefix/bin"` would be true for plain /usr/local on a machine
    # without Homebrew there (stock Linux/WSL, Apple Silicon Macs).
    if grep -q -- '-x "\$brew_prefix/bin/brew"' "$f" && ! grep -q -- '-d "\$brew_prefix/bin"' "$f"; then
        ok "$desc"
    else
        fail "$desc"
    fi
}

test_sheldon_plugins_pinned() {
    local desc="every sheldon plugin is pinned to a commit (rev), not tracking a branch"
    local toml="$SCRIPTS_DIR/../.config/sheldon/plugins.toml"
    local github_count rev_count
    github_count=$(grep -c '^github = ' "$toml")
    rev_count=$(grep -c '^rev = ' "$toml")
    if [[ "$github_count" -gt 0 && "$github_count" == "$rev_count" ]]; then
        ok "$desc ($rev_count/$github_count pinned)"
    else
        fail "$desc ($rev_count/$github_count pinned)"
    fi
}

test_gitignore_blocks_credential_paths() {
    local desc=".gitignore defense-in-depth covers common credential paths"
    local gi="$SCRIPTS_DIR/../.gitignore"
    local pattern missing=()
    for pattern in '.aws' '.config/gcloud' '.docker' '.kube' '.netrc' '.npmrc' '.pgpass' '.env'; do
        grep -qxF "$pattern" "$gi" || missing+=("$pattern")
    done
    if [[ ${#missing[@]} -eq 0 ]]; then
        ok "$desc"
    else
        fail "$desc (missing: ${missing[*]})"
    fi
}

test_zsh_history_permissions_hardened() {
    local desc="01-options.zsh chmods HISTFILE to 600 (global umask 022 would leave it 644)"
    local f="$SCRIPTS_DIR/../.config/zsh/01-options.zsh"
    if grep -q 'chmod 600 "\$HISTFILE"' "$f"; then
        ok "$desc"
    else
        fail "$desc"
    fi
}

test_starship_cache_files_created_private() {
    local desc="aws_session.sh and gcloud_session.sh cache under the user's cache dir (not shared \$TMPDIR), files 600 in a 700 directory"
    local root; root="$(mktemp -d)"
    local home="$root/home" tmp="$root/tmp" d="$SCRIPTS_DIR/../.config/starship" good=true xdg dir f
    mkdir -p "$home/.aws" "$home/.config/gcloud" "$tmp"
    for xdg in "" "$root/xdg"; do
        dir="${xdg:-$home/.cache}/starship-session"
        env -i PATH="$PATH" HOME="$home" TMPDIR="$tmp" XDG_CACHE_HOME="$xdg" AWS_PROFILE=dev "$d/aws_session.sh" >/dev/null
        env -i PATH="$PATH" HOME="$home" TMPDIR="$tmp" XDG_CACHE_HOME="$xdg" "$d/gcloud_session.sh" >/dev/null
        for f in "$dir/aws-dev.cache" "$dir/gcloud.cache"; do
            wait_for_file "$f" || { good=false; echo "    never appeared: $f"; continue; }
            [[ -n "$(find "$f" -perm 600)" ]] || { good=false; echo "    not mode 600: $f"; }
        done
        [[ -n "$(find "$dir" -maxdepth 0 -perm 700 2>/dev/null)" ]] || { good=false; echo "    not mode 700: $dir"; }
    done
    sleep 0.3  # let any in-flight refresh release its lock before cleanup
    [[ -z "$(ls -A "$tmp")" ]] || { good=false; echo "    something was written to TMPDIR: $(ls -A "$tmp")"; }
    rm -rf "$root"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

# Runs a starship/*.sh script with an isolated HOME/TMPDIR so the real
# ~/.aws, ~/.config/gcloud and cache files can't influence the result.
# $1=home $2=tmp $3=AWS_PROFILE ("" = unset) $4=script name
run_starship_script() {
    local home="$1" tmp="$2" profile="$3" script="$4"
    rm -rf "$tmp"; mkdir -p "$tmp"
    if [[ -n "$profile" ]]; then
        env -i PATH="$PATH" HOME="$home" TMPDIR="$tmp" AWS_PROFILE="$profile" \
            "$SCRIPTS_DIR/../.config/starship/$script"
    else
        env -i PATH="$PATH" HOME="$home" TMPDIR="$tmp" \
            "$SCRIPTS_DIR/../.config/starship/$script"
    fi
}

test_starship_separator_independent_of_sessions() {
    local desc="separator is always shown, regardless of AWS or gcloud state; gcloud is not gated on AWS"
    local root; root="$(mktemp -d)"
    local home="$root/home" tmp="$root/tmp"
    mkdir -p "$home/.aws" "$home/.config/gcloud"
    local good=true

    # No profile / profile without a session / expired / live: the separator
    # prints identically every time, and gcloud shows regardless.
    local state
    for state in none nosession expired live; do
        local profile=dev
        case "$state" in
            none) profile="" ;;
            nosession) rm -f "$home/.aws/credentials" ;;
            expired) printf '[dev]\nx_security_token_expires = 2000-01-01T00:00:00Z\n' > "$home/.aws/credentials" ;;
            live) printf '[dev]\nx_security_token_expires = 2099-01-01T00:00:00Z\n' > "$home/.aws/credentials" ;;
        esac
        [[ "$(run_starship_script "$home" "$tmp" "$profile" aws_gcloud_separator.sh)" == " │" ]] || { good=false; echo "    separator wrong for AWS state: $state"; }
        [[ -n "$(run_starship_script "$home" "$tmp" "$profile" gcloud_session.sh)" ]] || { good=false; echo "    gcloud hidden for AWS state: $state"; }
    done

    # Separator stays even when gcloud was never set up (gcloud segment silent).
    rm -rf "$home/.config/gcloud"
    [[ -z "$(run_starship_script "$home" "$tmp" "" gcloud_session.sh)" ]] || good=false
    [[ "$(run_starship_script "$home" "$tmp" "" aws_gcloud_separator.sh)" == " │" ]] || good=false

    rm -rf "$root"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

# Polls until $1 exists and is non-empty, up to ~10s.
wait_for_file() {
    local _
    for _ in $(seq 100); do [[ -s "$1" ]] && return 0; sleep 0.1; done
    return 1
}

test_starship_first_render_shows_everything() {
    local desc="cold cache: first render is a non-empty placeholder for AWS/gcloud (separator intact); once refreshed, real values show"
    local root; root="$(mktemp -d)"
    local home="$root/home" tmp="$root/tmp" d="$SCRIPTS_DIR/../.config/starship"
    mkdir -p "$home/.aws" "$home/.config/gcloud/configurations" "$tmp"
    printf '[dev]\nx_security_token_expires = 2099-01-01T00:00:00Z\n' > "$home/.aws/credentials"
    echo default > "$home/.config/gcloud/active_config"
    printf '[core]\nproject = myproj\naccount = a@b.c\n' > "$home/.config/gcloud/configurations/config_default"
    local e=(env -i PATH="$PATH" HOME="$home" TMPDIR="$tmp" AWS_PROFILE=dev)
    local good=true
    "${e[@]}" "$d/aws_session.sh" > "$root/a" &
    "${e[@]}" "$d/aws_gcloud_separator.sh" > "$root/s" &
    "${e[@]}" "$d/gcloud_session.sh" > "$root/g" &
    wait
    [[ -s "$root/a" && "$(<"$root/s")" == " │" && -s "$root/g" ]] || { good=false; echo "    cold render had an empty segment"; }
    # Background refresh fills the cache; the next render shows real values.
    wait_for_file "$home/.cache/starship-session/aws-dev.cache" || { good=false; echo "    aws cache never appeared"; }
    wait_for_file "$home/.cache/starship-session/gcloud.cache" || { good=false; echo "    gcloud cache never appeared"; }
    grep -q 'dev .*H' <<< "$("${e[@]}" "$d/aws_session.sh" 2>/dev/null)" || { good=false; echo "    aws real value missing after refresh"; }
    grep -q 'myproj' <<< "$("${e[@]}" "$d/gcloud_session.sh" 2>/dev/null)" || { good=false; echo "    gcloud real value missing after refresh"; }
    sleep 0.3  # let any in-flight refresh release its lock before cleanup
    rm -rf "$root"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_session_cache_cold_render_never_blocks() {
    local desc="session_cache_serve returns a placeholder immediately on a cold cache even when compute is slow, then serves the computed value"
    local root; root="$(mktemp -d)"
    local lib="$SCRIPTS_DIR/../.config/starship/lib/session_cache.sh" good=true
    local cache="$root/c.cache" out t0 t1 ms
    t0=$(date +%s%N)
    out="$(
        compute() { sleep 2; printf ' real'; }
        source "$lib"
        session_cache_serve "$cache" 5 compute
    )"
    t1=$(date +%s%N); ms=$(( (t1 - t0) / 1000000 ))
    [[ "$out" == " …" ]] || { good=false; echo "    cold output: '$out'"; }
    [[ "$ms" -lt 800 ]] || { good=false; echo "    cold render took ${ms}ms"; }
    # Custom placeholder is honored.
    out="$(
        compute() { sleep 1; printf ' x'; }
        source "$lib"
        session_cache_serve "$root/d.cache" 5 compute " …!"
    )"
    [[ "$out" == " …!" ]] || { good=false; echo "    custom placeholder: '$out'"; }
    # After the background compute finishes, the real value is served.
    wait_for_file "$cache" || { good=false; echo "    cache never written"; }
    out="$(compute() { printf ' unused'; }; source "$lib"; session_cache_serve "$cache" 5 compute)"
    [[ "$out" == " real" ]] || { good=false; echo "    warm output: '$out'"; }
    sleep 1.2  # the second slow compute above is still releasing its lock
    rm -rf "$root"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

# Runs pull_windows_alacritty in a subshell against fixtures; prints the
# resulting FAILURES count. $1 = work dir, $2 = "dry" for dry-run mode.
run_pull_alacritty() {
    local work="$1" mode="${2:-}"
    (
        export HOME="$work/home"
        mkdir -p "$HOME"
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_here.sh --yes >/dev/null
        # shellcheck disable=SC2034  # read by pull_windows_alacritty
        BACKUP_ROOT="$work/backup"
        # shellcheck disable=SC2034
        [[ "$mode" == dry ]] && DRY_RUN=true
        pull_windows_alacritty "$work/win.toml" "$work/base.toml" "$work/frag.toml" >/dev/null
        echo "$FAILURES"
    )
}

test_pull_alacritty_strips_wsl_fragment() {
    local desc="pull_windows_alacritty writes Windows file minus WSL fragment into repo base"
    local work; work="$(mktemp -d)"
    printf '[font]\nsize = 12\n' > "$work/new_base.toml"
    printf '# wsl\n[terminal.shell]\nprogram = "wsl"\n' > "$work/frag.toml"
    cat "$work/new_base.toml" "$work/frag.toml" > "$work/win.toml"
    printf '[font]\nsize = 11\n' > "$work/base.toml"
    local failures; failures="$(run_pull_alacritty "$work")"
    if [[ "$failures" == 0 ]] && cmp -s "$work/base.toml" "$work/new_base.toml" \
        && [[ -f "$work/backup/alacritty_repo/alacritty.toml" ]]; then
        ok "$desc"
    else
        fail "$desc (failures=$failures, base: $(<"$work/base.toml"))"
    fi
    rm -rf "$work"
}

test_pull_alacritty_refuses_unsplittable_file() {
    local desc="pull_windows_alacritty refuses (and leaves repo untouched) when fragment is absent"
    local work; work="$(mktemp -d)"
    printf '# wsl\n[terminal.shell]\nprogram = "wsl"\n' > "$work/frag.toml"
    printf '[font]\nsize = 12\n' > "$work/win.toml"
    printf '[font]\nsize = 11\n' > "$work/base.toml"
    local failures; failures="$(run_pull_alacritty "$work")"
    if [[ "$failures" == 1 && "$(<"$work/base.toml")" == $'[font]\nsize = 11' ]]; then
        ok "$desc"
    else
        fail "$desc (failures=$failures)"
    fi
    rm -rf "$work"
}

test_pull_alacritty_dry_run_writes_nothing() {
    local desc="pull_windows_alacritty --dry-run leaves repo base and backup untouched"
    local work; work="$(mktemp -d)"
    printf '# wsl\nprogram = "wsl"\n' > "$work/frag.toml"
    { printf '[font]\nsize = 12\n'; cat "$work/frag.toml"; } > "$work/win.toml"
    printf '[font]\nsize = 11\n' > "$work/base.toml"
    local failures; failures="$(run_pull_alacritty "$work" dry)"
    if [[ "$failures" == 0 && "$(<"$work/base.toml")" == $'[font]\nsize = 11' && ! -e "$work/backup" ]] \
        && ! ls "$work"/base.toml.tmp.* >/dev/null 2>&1; then
        ok "$desc"
    else
        fail "$desc (failures=$failures)"
    fi
    rm -rf "$work"
}

test_platform_lib_detects_os() {
    local desc="platform.sh sets OS from uname and IS_WSL only for a Linux kernel with 'microsoft' in its release"
    local lib="$SCRIPTS_DIR/lib/platform.sh" good=true work; work="$(mktemp -d)"
    local c
    for c in "Darwin:23.0.0:false" "Linux:6.1.0-generic:false" "Linux:6.6.0-microsoft-standard-WSL2:true" "Darwin:5.15-microsoft:false"; do
        IFS=: read -r os rel want <<< "$c"
        printf '#!/bin/sh\ncase "$1" in -s) echo %s ;; -r) echo %s ;; esac\n' "$os" "$rel" > "$work/uname"
        chmod +x "$work/uname"
        [[ "$(PATH="$work:$PATH"; source "$lib"; echo "$OS $IS_WSL")" == "$os $want" ]] || { good=false; echo "    wrong for $c"; }
    done
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_platform_lib_win_env_path() {
    local desc="platform.sh win_env_path finds cmd.exe on PATH, else at C:\\Windows\\System32 via wslpath (appendWindowsPath=false), else prints nothing"
    local lib="$SCRIPTS_DIR/lib/platform.sh" good=true work out; work="$(mktemp -d)"
    mkdir -p "$work/bin" "$work/onpath" "$work/win"
    # wslpath: C:\Windows\System32\cmd.exe -> the fake Windows one next to bin/;
    # C:\Users\X -> /mnt/c/Users/X
    cat > "$work/bin/wslpath" <<'STUB'
#!/bin/sh
[ "$1" = -u ] && shift
case "$1" in
    'C:\Windows\System32\cmd.exe') echo "$(dirname "$0")/../win/cmd.exe" ;;
    'C:\Users\'*) echo "/mnt/c/Users/${1##*\\}" ;;
    *) exit 1 ;;
esac
STUB
    # cmd.exe stubs answering %USERPROFILE%, with the CRLF the real one prints
    printf '#!/bin/sh\nprintf '"'"'%%s\\r\\n'"'"' '"'"'C:\\Users\\%s'"'"'\n' fallback > "$work/win/cmd.exe"
    printf '#!/bin/sh\nprintf '"'"'%%s\\r\\n'"'"' '"'"'C:\\Users\\%s'"'"'\n' onpath > "$work/onpath/cmd.exe"
    chmod +x "$work/bin/wslpath" "$work/win/cmd.exe" "$work/onpath/cmd.exe"
    # PATH without any real Windows directory, so a WSL host's own cmd.exe can't answer
    local base="$work/bin:/usr/bin:/bin"
    out="$(PATH="$work/onpath:$base"; source "$lib"; win_env_path USERPROFILE)"
    [[ "$out" == /mnt/c/Users/onpath ]] || { good=false; echo "    on PATH: '$out'"; }
    out="$(PATH="$base"; source "$lib"; win_env_path USERPROFILE)"
    [[ "$out" == /mnt/c/Users/fallback ]] || { good=false; echo "    fallback: '$out'"; }
    rm "$work/win/cmd.exe"
    out="$(PATH="$base"; source "$lib"; win_env_path USERPROFILE; echo "rc=$?")"
    [[ "$out" == rc=0 ]] || { good=false; echo "    no cmd.exe: '$out'"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

# _win_stubs WORK: WORK/bin gets a wslpath that maps C:\X\Y to WORK/c/X/Y and
# a cmd.exe on PATH that answers `where nvim` with C:\nvim\nvim.exe when
# WORK/c/nvim/nvim.exe exists; WORK/c is created.
_win_stubs() {
    mkdir -p "$1/bin" "$1/c"
    cat > "$1/bin/wslpath" <<'STUB'
#!/bin/sh
[ "$1" = -u ] && shift
case "$1" in
    C:\\*) printf '%s/../c/%s\n' "$(dirname "$0")" "$(printf '%s' "${1#C:\\}" | tr '\\' /)" ;;
    *) exit 1 ;;
esac
STUB
    cat > "$1/bin/cmd.exe" <<'STUB'
#!/bin/sh
c="$(dirname "$0")/../c"
case "$2" in
    'where nvim') [ -e "$c/nvim/nvim.exe" ] && printf '%s\r\n' 'C:\nvim\nvim.exe' 'C:\other\nvim.exe' ;;
esac
STUB
    chmod +x "$1/bin/wslpath" "$1/bin/cmd.exe"
}

test_platform_lib_win_which() {
    local desc="platform.sh win_which prints the WSL path of the first match on the Windows PATH, or nothing"
    local lib="$SCRIPTS_DIR/lib/platform.sh" good=true work out; work="$(mktemp -d)"
    _win_stubs "$work"
    mkdir -p "$work/c/nvim"; : > "$work/c/nvim/nvim.exe"
    out="$(PATH="$work/bin:/usr/bin:/bin"; source "$lib"; win_which nvim)"
    [[ "$out" == "$work/bin/../c/nvim/nvim.exe" ]] || { good=false; echo "    found: '$out'"; }
    rm "$work/c/nvim/nvim.exe"
    out="$(PATH="$work/bin:/usr/bin:/bin"; source "$lib"; win_which nvim; echo "rc=$?")"
    [[ "$out" == rc=0 ]] || { good=false; echo "    missing: '$out'"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_sync_restores_windows_nvim_plugins() {
    local desc="sync_to_host restore_win_nvim_plugins runs the Windows nvim.exe headless from the profile dir (install, then restore + clean, keeping the repo's lockfile), counts a failure, and does nothing without nvim.exe or Windows lazy.nvim, or in --dry-run"
    local work good=true out; work="$(mktemp -d)"
    _win_stubs "$work"
    local profile="$work/c/Users/me"
    mkdir -p "$profile/AppData/Local/nvim-data/lazy/lazy.nvim" "$profile/AppData/Local/nvim" "$work/c/nvim"
    # like lazy.nvim, every run rewrites the config's lockfile (relative: it runs in the profile dir)
    printf '#!/bin/sh\necho "$(pwd) $*" >> "%s/nvim.args"\necho rewritten > AppData/Local/nvim/lazy-lock.json\nexit "${FAKE_NVIM_RC:-0}"\n' "$work" > "$work/c/nvim/nvim.exe"
    chmod +x "$work/c/nvim/nvim.exe"
    # restore PROFILE [ARGS...]: sources sync_to_host.sh and runs the function; prints its output and FAILURES
    restore() {
        local p="$1"; shift
        ( PATH="$work/bin:/usr/bin:/bin"; source "$SCRIPTS_DIR/sync_to_host.sh" "$@" >/dev/null
          restore_win_nvim_plugins "$p"; echo "failures=$FAILURES" )
    }
    out="$(restore "$profile" --yes)"
    local pdir; pdir="$(cd "$profile" && pwd)"
    [[ "$(sed -n 1p "$work/nvim.args" 2>/dev/null)" == "$pdir --headless +Lazy! install +qa" ]] \
        && grep -qx "$pdir --headless +Lazy! restore +Lazy! clean .*" <<< "$(sed -n 2p "$work/nvim.args")" \
        && [[ "$out" == *"Windows-native Neovim"*"Plugins match lazy-lock.json"*"failures=0"* ]] \
        && cmp -s "$profile/AppData/Local/nvim/lazy-lock.json" "$SCRIPTS_DIR/../.config/nvim/lazy-lock.json" \
        || { good=false; echo "    restore: $out / $(cat "$work/nvim.args" 2>/dev/null)"; }
    out="$(FAKE_NVIM_RC=1 restore "$profile" --yes)"
    [[ "$out" == *"Plugin restore failed — run :Lazy in Windows-native Neovim"*"failures=1"* ]] || { good=false; echo "    failure: $out"; }
    rm -f "$work/nvim.args"
    out="$(restore "$profile" --dry-run --yes)"
    [[ ! -e "$work/nvim.args" && "$out" == *"Would restore Windows-native Neovim"* ]] || { good=false; echo "    dry run: $out"; }
    rm -rf "$profile/AppData/Local/nvim-data/lazy/lazy.nvim"
    out="$(restore "$profile" --yes)"
    [[ ! -e "$work/nvim.args" && "$out" == failures=0 ]] || { good=false; echo "    no lazy.nvim: $out"; }
    mkdir -p "$profile/AppData/Local/nvim-data/lazy/lazy.nvim"; rm "$work/c/nvim/nvim.exe"
    out="$(restore "$profile" --yes)"
    [[ "$out" == failures=0 ]] || { good=false; echo "    no nvim.exe: $out"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

# Runs an install script with every external command stubbed to log its own
# argv, so the sequence of commands it would run can be asserted without
# installing anything. $1 = script, $2 = space-separated stub names,
# remaining args = extra env (FAKE_OS=, FAKE_REL=, FAKE_SUDO_DENIED=1 to
# make every sudo call fail; FAKE_ZSH_VERSION=/FAKE_FZF_VERSION=/
# FAKE_SHELDON_VERSION= for what `<tool> --version` reports, and
# FAKE_UPGRADE_FIXES="fzf" to make a package-manager upgrade of that tool
# bring it to a current version). `--version` calls are answered but not
# logged: the log is the list of actions taken. Prints the log, then
# "exit=N". With ONLY_STUBS=1 the real /usr/bin and /bin are NOT on PATH
# (only the few coreutils the scripts need, linked into $work/sys), so a
# tool the host happens to have installed (zsh, fzf, ...) can't make the
# script skip an install the test expects to see.
run_install_script_stubbed() {
    local script="$1" names="$2"; shift 2
    local work stubs name; work="$(mktemp -d)"; stubs="$work/bin"
    mkdir -p "$stubs" "$work/home"
    local path_tail="/usr/bin:/bin" arg
    for arg in "$@"; do
        if [[ "$arg" == ONLY_STUBS=1 ]]; then
            mkdir -p "$work/sys"
            for name in bash env basename dirname mkdir ln id sed cat grep mktemp rm tee chmod; do
                ln -s "$(command -v "$name")" "$work/sys/$name"
            done
            path_tail="$work/sys"
        fi
    done
    cat > "$stubs/_stub" <<'STUB'
#!/usr/bin/env bash
me="$(basename "$0")"
state="$(dirname "$LOG")/versions"
# Read what is piped in, as the real command would (`echo ... | sudo tee`):
# a stub that left it unread could fail the writer with SIGPIPE.
if [[ -p /dev/stdin ]]; then cat > /dev/null; fi
if [[ "${1:-}" == --version ]]; then
    case "$me" in
        zsh) v="${FAKE_ZSH_VERSION:-5.9}" ;;
        fzf) v="${FAKE_FZF_VERSION:-0.67.0}" ;;
        sheldon) v="${FAKE_SHELDON_VERSION:-0.8.5}" ;;
        gitleaks) v="${FAKE_GITLEAKS_VERSION:-8.30.1}" ;;
        *) v="1.0.0" ;;
    esac
    [[ -f "$state/$me" ]] && v="$(cat "$state/$me")"
    echo "$me $v (stub)"
    exit 0
fi
# A package-manager upgrade of a tool listed in FAKE_UPGRADE_FIXES makes
# that tool report a current version from then on.
if [[ "$*" == *upgrade* ]]; then
    for fixed in ${FAKE_UPGRADE_FIXES:-}; do
        if [[ " $* " == *" $fixed "* ]]; then mkdir -p "$state"; echo "99.0.0" > "$state/$fixed"; fi
    done
fi
case "$me" in
    uname) case "${1:-}" in -r) echo "${FAKE_REL:-6.1.0}" ;; -m) echo "${FAKE_ARCH:-x86_64}" ;; *) echo "${FAKE_OS:-Linux}" ;; esac; exit 0 ;;
    brew) [[ "${1:-}" == "--prefix" ]] && { echo "$FAKE_PREFIX"; exit 0; } ;;
    sudo) if [[ -n "${FAKE_SUDO_DENIED:-}" ]]; then echo "sudo $*" >> "$LOG"; exit 1; fi ;;
    git) [[ "${1:-}" == clone ]] && mkdir -p "${@: -1}"
         [[ " $* " == *" checkout "* && -n "${FAKE_GIT_CHECKOUT_FAILS:-}" ]] && { echo "git $*" >> "$LOG"; exit 1; } ;;
    # Docker's apt key: FAKE_GPG_FPR stands in for a key that is not Docker's.
    gpg) if [[ " $* " == *" --show-keys "* ]]; then
             echo "pub:-:4096:1:8D81803C0EBFCD88:1487788586:::-:::escaESCA::::::23::0:"
             echo "fpr:::::::::${FAKE_GPG_FPR:-9DC858229FC7DD38854AE2D88D81803C0EBFCD88}:"
             echo "sub:-:4096:1:7EA0A9C3F273FCD8:1487788586::::::s::::::23:"
             echo "fpr:::::::::D3306A018370199E527AE7997EA0A9C3F273FCD8:"
         fi ;;
esac
echo "$(basename "$0") $*" >> "$LOG"
exit 0
STUB
    chmod +x "$stubs/_stub"
    for name in $names; do ln -s _stub "$stubs/$name"; done
    # With the real /usr/bin off PATH, `uname` has to be a stub too: the
    # scripts ask it which OS they are on (FAKE_OS, default Linux).
    if [[ "$path_tail" == "$work/sys" && ! -e "$stubs/uname" ]]; then ln -s _stub "$stubs/uname"; fi
    : > "$work/log"
    ( cd "$work" && env -i PATH="$stubs:$path_tail" HOME="$work/home" USER=tester \
        LOG="$work/log" FAKE_PREFIX="$work/prefix" ZSH_TOOLS_BREW_PREFIXES= "$@" bash "$script" </dev/null >/dev/null 2>&1
      rc=$?; sed "s#$work#TMP#g" "$work/log"; echo "exit=$rc" )
    rm -rf "$work"
}

test_install_zsh_tools_command_sequence() {
    local desc="install_zsh_tools.sh: installs zsh + runtime tools first (brew or apt), then starship/sheldon; falls back to curl/cargo without brew"
    local script="$SCRIPTS_DIR/install_zsh_tools.sh" out good=true
    # brew path, nothing but brew/curl/cargo present: everything is installed via brew
    out="$(run_install_script_stubbed "$script" "brew curl cargo starship sheldon zsh" ONLY_STUBS=1)"
    [[ "$out" == *"brew install fzf"* && "$out" == *"brew install ripgrep"* \
        && "$out" == *"brew install eza"* && "$out" == *"brew install zoxide"* \
        && "$out" == *"exit=0"* ]] || { good=false; echo "    brew path: $out"; }
    # abbreviations are plain zsh now: no third-party tap, nothing to install
    [[ "$out" != *"olets"* && "$out" != *"abbr"* && "$out" != *"brew tap"* ]] || { good=false; echo "    zsh-abbr should no longer be installed: $out"; }
    [[ "$out" != *"brew install starship"* && "$out" != *"brew install zsh"$'\n'* ]] || good=false   # already on PATH -> not reinstalled
    # zsh itself comes first, before the tools its config uses
    out="$(run_install_script_stubbed "$script" "brew curl cargo starship sheldon" ONLY_STUBS=1)"
    [[ "$out" == *"brew install zsh"*"brew install fzf"* ]] || { good=false; echo "    order: $out"; }
    # apt path: no brew, apt-get + sudo stubbed
    out="$(run_install_script_stubbed "$script" "sudo apt-get curl cargo starship zsh" ONLY_STUBS=1)"
    [[ "$out" == *"sudo apt-get update"* && "$out" == *"sudo apt-get install -y fd-find"* \
        && "$out" == *"sudo apt-get install -y ripgrep"* \
        && "$out" == *"cargo install --locked sheldon@"* && "$out" != *"brew"* && "$out" == *"exit=0"* ]] || { good=false; echo "    apt path: $out"; }
    [[ "$(grep -c 'apt-get update' <<< "$out")" == 1 ]] || { good=false; echo "    apt-get update should run exactly once"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_zsh_tools_runs_first_on_fresh_machine() {
    local desc="install_zsh_tools.sh: with no sheldon config on the host yet (run before sync_to_host.sh) it locks against the repo's plugins.toml; an existing host config is used as-is"
    local script="$SCRIPTS_DIR/install_zsh_tools.sh" out good=true
    local repo_toml; repo_toml="$(cd "$SCRIPTS_DIR/.." && pwd)/.config/sheldon/plugins.toml"
    out="$(run_install_script_stubbed "$script" "brew curl starship sheldon zsh" ONLY_STUBS=1)"
    [[ "$out" == *"sheldon --config-file $repo_toml lock"* && "$out" == *"exit=0"* ]] || { good=false; echo "    fresh: $out"; }
    local cfg; cfg="$(mktemp -d)"; mkdir -p "$cfg/sheldon"; : > "$cfg/sheldon/plugins.toml"
    out="$(run_install_script_stubbed "$script" "brew curl starship sheldon zsh" ONLY_STUBS=1 XDG_CONFIG_HOME="$cfg")"
    [[ "$out" == *$'\n'"sheldon lock"$'\n'* && "$out" != *"--config-file"* ]] || { good=false; echo "    existing config: $out"; }
    rm -rf "$cfg"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_zsh_tools_survives_restricted_machine() {
    local desc="install_zsh_tools.sh: sudo denied or no package manager is a warning, not an abort (later steps still run, sudo asked once); exit is non-zero only when zsh itself is missing"
    local script="$SCRIPTS_DIR/install_zsh_tools.sh" out good=true
    # sudo denied, zsh already there: carries on to sheldon, asks sudo once, exits 0
    out="$(run_install_script_stubbed "$script" "sudo apt-get curl cargo starship zsh" ONLY_STUBS=1 FAKE_SUDO_DENIED=1)"
    [[ "$(grep -c '^sudo ' <<< "$out")" == 1 && "$out" == *"cargo install --locked sheldon@"* && "$out" == *"exit=0"* ]] || { good=false; echo "    sudo denied: $out"; }
    # sudo denied and no zsh: still runs every later step, then reports failure
    out="$(run_install_script_stubbed "$script" "sudo apt-get curl cargo starship" ONLY_STUBS=1 FAKE_SUDO_DENIED=1)"
    [[ "$out" == *"cargo install --locked sheldon@"* && "$out" == *"exit=1"* ]] || { good=false; echo "    sudo denied, no zsh: $out"; }
    # no package manager at all
    out="$(run_install_script_stubbed "$script" "curl cargo starship zsh" ONLY_STUBS=1)"
    [[ "$out" != *"brew"* && "$out" != *"apt-get"* && "$out" == *"cargo install --locked sheldon@"* && "$out" == *"exit=0"* ]] || { good=false; echo "    no-pm: $out"; }
    out="$(run_install_script_stubbed "$script" "curl cargo starship" ONLY_STUBS=1)"
    [[ "$out" == *"exit=1"* ]] || { good=false; echo "    no-pm, no zsh: $out"; }
    # without brew, starship is the pinned release (no sudo, no tty prompt, no script piped into sh)
    out="$(run_install_script_stubbed "$script" "curl sh cargo zsh" ONLY_STUBS=1)"
    [[ "$out" == *"https://github.com/starship/starship/releases/download/v"* && "$out" != *$'\n'"sh "* ]] || { good=false; echo "    starship fallback: $out"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_zsh_tools_machine_local_settings() {
    local desc="install_zsh_tools.sh: ZSH_TOOLS_SKIP covers every tool (incl. starship/sheldon); the untracked install.local.sh sets it per machine and adds extras; an env value wins over the file"
    local script="$SCRIPTS_DIR/install_zsh_tools.sh" out good=true
    out="$(run_install_script_stubbed "$script" "brew curl cargo zsh" ONLY_STUBS=1 ZSH_TOOLS_SKIP="eza bat starship sheldon")"
    [[ "$out" != *"brew install eza"* && "$out" != *"brew install bat"* \
        && "$out" != *"starship"* && "$out" != *"sheldon"* && "$out" == *"brew install fzf"* && "$out" == *"exit=0"* ]] || { good=false; echo "    skip: $out"; }
    # per-machine file: found at $XDG_CONFIG_HOME/dot_files/install.local.sh
    local cfg; cfg="$(mktemp -d)"; mkdir -p "$cfg/dot_files"
    printf 'ZSH_TOOLS_SKIP="eza starship"\ninstall_local_extras() { brew install work-only-tool; }\n' > "$cfg/dot_files/install.local.sh"
    out="$(run_install_script_stubbed "$script" "brew curl cargo zsh sheldon" ONLY_STUBS=1 XDG_CONFIG_HOME="$cfg")"
    [[ "$out" != *"brew install eza"* && "$out" != *"starship"* && "$out" == *"brew install bat"* \
        && "$out" == *"brew install work-only-tool"* && "$out" == *"exit=0"* ]] || { good=false; echo "    local file: $out"; }
    # extras run last, after the standard tools
    [[ "$out" == *"sheldon"*"brew install work-only-tool"* ]] || { good=false; echo "    extras should run last"; }
    # explicit path, and the environment beats the file
    out="$(run_install_script_stubbed "$script" "brew curl cargo zsh sheldon starship" ONLY_STUBS=1 DOTFILES_INSTALL_LOCAL="$cfg/dot_files/install.local.sh" ZSH_TOOLS_SKIP="bat")"
    [[ "$out" == *"brew install eza"* && "$out" != *"brew install bat"* && "$out" == *"brew install work-only-tool"* ]] || { good=false; echo "    env over file: $out"; }
    # no file at all is fine, and the file is never looked for inside the repo
    ! grep -q 'install\.local\.sh' <<< "$(git -C "$SCRIPTS_DIR/.." ls-files)" || { good=false; echo "    install.local.sh must stay untracked"; }
    rm -rf "$cfg"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_zsh_tools_linux_uses_apt_not_brew() {
    local desc="install_zsh_tools.sh: Linux with apt never uses a Homebrew that is also installed; macOS uses Homebrew"
    local script="$SCRIPTS_DIR/install_zsh_tools.sh" zsh_env="$SCRIPTS_DIR/../.config/zsh/00-env.zsh" out good=true
    # Linux, both present, nothing installed: packages via apt, starship and
    # sheldon via their own installers, brew never called
    out="$(run_install_script_stubbed "$script" "brew sudo apt-get curl cargo" ONLY_STUBS=1)"
    [[ "$out" == *"sudo apt-get install -y zsh"* && "$out" == *"sudo apt-get install -y fzf"* \
        && "$out" == *"starship/starship/releases/download/"* && "$out" == *"cargo install --locked sheldon@"* ]] || { good=false; echo "    Linux install: $out"; }
    ! grep -q '^brew ' <<< "$out" || { good=false; echo "    brew must not be called on Linux with apt: $out"; }
    # ...and an old tool is upgraded through apt, not brew
    out="$(run_install_script_stubbed "$script" "brew sudo apt-get curl cargo git zsh fzf fd rg bat eza zoxide starship sheldon" ONLY_STUBS=1 FAKE_FZF_VERSION=0.44.1)"
    [[ "$out" == *"sudo apt-get install -y --only-upgrade fzf"* ]] || { good=false; echo "    Linux upgrade: $out"; }
    ! grep -q '^brew ' <<< "$out" || { good=false; echo "    brew must not be called for a Linux upgrade: $out"; }
    # macOS: Homebrew, also when an apt-get happens to exist
    out="$(run_install_script_stubbed "$script" "brew sudo apt-get curl cargo" ONLY_STUBS=1 FAKE_OS=Darwin)"
    [[ "$out" == *"brew install zsh"* && "$out" == *"brew install fzf"* && "$out" == *"brew install starship"* \
        && "$out" == *"brew install sheldon"* && "$out" != *"apt-get"* ]] || { good=false; echo "    macOS install: $out"; }
    # a Linux distro without apt still gets to use a Homebrew that is on PATH
    out="$(run_install_script_stubbed "$script" "brew curl cargo" ONLY_STUBS=1)"
    [[ "$out" == *"brew install zsh"* && "$out" == *"brew install starship"* ]] || { good=false; echo "    Linux without apt: $out"; }
    # neither file puts Homebrew-on-Linux's directory on PATH
    # (one grep, no pipe: `grep -q` closing a pipe early can fail the writer
    # under pipefail and hide a match; comments may mention it, code may not)
    ! grep -qE '^[^#]*linuxbrew' "$zsh_env" "$script" || { good=false; echo "    linuxbrew is still referenced in code"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

# _version_probe FILE NAME VERSION: a stand-in command that reports VERSION and
# logs any other call, for tests that need two copies of one tool in
# different directories to report different versions.
_version_probe() {
    # shellcheck disable=SC2016  # $1, $* and $LOG are for the generated script
    printf '#!/bin/sh\nif [ "$1" = --version ]; then echo "%s %s"; else echo "%s $*" >> "$LOG"; fi\n' "$2" "$3" "$2" > "$1"
    chmod +x "$1"
}

test_install_zsh_tools_path_order_matches_zsh() {
    local desc="install_zsh_tools.sh: looks commands up in zsh's order (Homebrew, ~/.cargo/bin, ~/.local/bin, the rest), so it judges the binary zsh will run"
    local script="$SCRIPTS_DIR/install_zsh_tools.sh" zsh_env="$SCRIPTS_DIR/../.config/zsh/00-env.zsh" out good=true
    local work; work="$(mktemp -d)"
    local home brew="$work/brew"

    # Homebrew has an old fzf, ~/.local/bin a new one. zsh would run
    # Homebrew's, so that is the one to judge: it gets upgraded, and when
    # that doesn't help the run fails instead of approving the other copy.
    home="$work/a"; mkdir -p "$home/.local/bin" "$home/.cargo/bin" "$home/.config/dot_files" "$brew/bin"
    _version_probe "$brew/bin/brew" brew 4.0.0
    _version_probe "$brew/bin/fzf" fzf 0.40.0
    _version_probe "$home/.local/bin/fzf" fzf 0.75.0
    # shellcheck disable=SC2016  # expanded when the installer sources the file
    echo 'install_local_extras() { echo "PATH=$PATH" >> "$LOG"; }' > "$home/.config/dot_files/install.local.sh"
    out="$(run_install_script_stubbed "$script" "curl cargo git zsh fd rg bat eza zoxide starship sheldon" ONLY_STUBS=1 HOME="$home" ZSH_TOOLS_BREW_PREFIXES="$work/missing $brew")"
    [[ "$out" == *"brew upgrade fzf"* && "$out" == *"exit=1"* ]] || { good=false; echo "    Homebrew's old fzf should be the one judged: $out"; }
    [[ "$out" == *"PATH=$brew/bin:$home/.cargo/bin:$home/.local/bin:"* ]] || { good=false; echo "    PATH order: $out"; }

    # No Homebrew: ~/.local/bin is ahead of the inherited PATH, so a new fzf
    # there is accepted although the distro's is old.
    home="$work/b"; mkdir -p "$home/.local/bin"
    _version_probe "$home/.local/bin/fzf" fzf 0.75.0
    out="$(run_install_script_stubbed "$script" "sudo apt-get curl cargo git zsh fzf fd rg bat eza zoxide starship sheldon" ONLY_STUBS=1 HOME="$home" FAKE_FZF_VERSION=0.44.1)"
    [[ "$out" != *"only-upgrade"* && "$out" != *"junegunn"* && "$out" == *"exit=0"* ]] || { good=false; echo "    ~/.local/bin should win over the inherited PATH: $out"; }

    # ~/.cargo/bin is ahead of ~/.local/bin, as in zsh.
    home="$work/c"; mkdir -p "$home/.local/bin" "$home/.cargo/bin"
    _version_probe "$home/.local/bin/sheldon" sheldon 0.6.0
    _version_probe "$home/.cargo/bin/sheldon" sheldon 0.8.5
    out="$(run_install_script_stubbed "$script" "sudo apt-get curl cargo git zsh fzf fd rg bat eza zoxide starship" ONLY_STUBS=1 HOME="$home")"
    [[ "$out" != *"cargo install --locked sheldon@"* && "$out" == *"exit=0"* ]] || { good=false; echo "    ~/.cargo/bin should win over ~/.local/bin: $out"; }

    # Both files must know the same Homebrew prefixes, in the same order.
    local zsh_prefixes sh_prefixes
    zsh_prefixes="$(sed -n 's/^typeset -ga DOTFILES_BREW_PREFIXES=(\(.*\))$/\1/p' "$zsh_env")"
    sh_prefixes="$(sed -n 's/.*ZSH_TOOLS_BREW_PREFIXES-\([^}]*\)}.*/\1/p' "$script")"
    [[ -n "$zsh_prefixes" && "$zsh_prefixes" == "$sh_prefixes" ]] || { good=false; echo "    Homebrew prefixes differ: 00-env.zsh='$zsh_prefixes' install_zsh_tools.sh='$sh_prefixes'"; }

    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_min_versions_lib() {
    local desc="min_versions.sh: versions compare number by number; installed_version reads the first dotted number; every listed tool has a minimum"
    local lib="$SCRIPTS_DIR/lib/min_versions.sh" good=true c a b want got
    for c in "0.48.0 0.48.0 ge" "0.67.0 0.48.0 ge" "0.9.9 0.48.0 lt" "0.47.9 0.48.0 lt" "5.8.1 5.8 ge" "5.8 5.8.1 lt" \
             "5.9 5.8.1 ge" "0.48 0.48.0 ge" "1.0 0.99.99 ge" "0.08.0 0.8.0 ge" "10.0 9.9 ge"; do
        read -r a b want <<< "$c"
        got="$(source "$lib"; version_ge "$a" "$b" && echo ge || echo lt)"
        [[ "$got" == "$want" ]] || { good=false; echo "    version_ge $a $b: got $got, want $want"; }
    done
    local work; work="$(mktemp -d)"
    printf '#!/bin/sh\necho "zsh 5.8.1 (x86_64-ubuntu-linux-gnu)"\n' > "$work/zsh"
    printf '#!/bin/sh\necho "0.44.1 (debian)"\n' > "$work/fzf"
    printf '#!/bin/sh\necho "sheldon 0.7.4"; echo "rustc 1.86.0 (05f9846f8 2025-03-31)"\n' > "$work/sheldon"
    printf '#!/bin/sh\necho "no version here"\n' > "$work/odd"
    chmod +x "$work"/*
    got="$(source "$lib"; echo "$(installed_version "$work/zsh")|$(installed_version "$work/fzf")|$(installed_version "$work/sheldon")|$(installed_version "$work/odd")|$(installed_version "$work/missing")")"
    [[ "$got" == "5.8.1|0.44.1|0.7.4||" ]] || { good=false; echo "    installed_version: $got"; }
    rm -rf "$work"
    got="$(source "$lib"; for t in "${MIN_VERSION_TOOLS[@]}"; do [[ "$(min_version_for "$t")" =~ ^[0-9]+(\.[0-9]+)+$ ]] || echo "$t"; done; min_version_for starship)"
    [[ -z "$got" ]] || { good=false; echo "    tools without a usable minimum (or starship has one): $got"; }
    # the fzf minimum is the one 40-tools.zsh's comment names
    grep -q "fzf >= $(source "$lib"; min_version_for fzf | cut -d. -f1,2)" "$SCRIPTS_DIR/../.config/zsh/40-tools.zsh" || { good=false; echo "    40-tools.zsh comment and MIN_VERSION_fzf disagree"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_zsh_tools_enforces_min_versions() {
    local desc="install_zsh_tools.sh: a tool older than its minimum is upgraded (package manager, then the project's own installer); still too old -> non-zero exit; current or skipped tools are left alone"
    local script="$SCRIPTS_DIR/install_zsh_tools.sh" out good=true
    local all="brew curl cargo git zsh fzf fd rg bat eza zoxide starship sheldon"
    # everything current: nothing is upgraded
    out="$(run_install_script_stubbed "$script" "$all" ONLY_STUBS=1)"
    [[ "$out" != *"upgrade"* && "$out" != *"junegunn"* && "$out" == *"sheldon"*"lock"* && "$out" == *"exit=0"* ]] || { good=false; echo "    current: $out"; }
    # old fzf, the package manager has a new enough one: upgraded there, nothing else touched
    out="$(run_install_script_stubbed "$script" "$all" ONLY_STUBS=1 FAKE_FZF_VERSION=0.44.1 FAKE_UPGRADE_FIXES=fzf)"
    [[ "$out" == *"brew upgrade fzf"* && "$out" != *"junegunn"* && "$out" == *"exit=0"* ]] || { good=false; echo "    brew upgrade: $out"; }
    # compared as numbers, not text: 0.9.0 is older than 0.48.0 although "0.9" sorts after "0.48"
    out="$(run_install_script_stubbed "$script" "$all" ONLY_STUBS=1 FAKE_FZF_VERSION=0.9.0 FAKE_UPGRADE_FIXES=fzf)"
    [[ "$out" == *"brew upgrade fzf"* && "$out" == *"exit=0"* ]] || { good=false; echo "    0.9.0 must count as older than 0.48.0: $out"; }
    # old fzf on apt, apt's is too old as well: falls back to fzf's pinned release
    # (the stubbed curl downloads nothing, so the checksum fails and it stays old -> exit 1)
    out="$(run_install_script_stubbed "$script" "sudo apt-get curl cargo git zsh fzf fd rg bat eza zoxide starship sheldon" ONLY_STUBS=1 FAKE_FZF_VERSION=0.44.1)"
    [[ "$out" == *"sudo apt-get install -y --only-upgrade fzf"*"https://github.com/junegunn/fzf/releases/download/v"* \
        && "$out" == *"exit=1"* ]] || { good=false; echo "    apt + upstream fallback: $out"; }
    # ...and the remaining steps still ran before it reported the failure
    [[ "$out" == *"junegunn"*"sheldon"*"lock"* ]] || { good=false; echo "    steps after a failed upgrade should still run: $out"; }
    # exactly at the minimum is accepted
    out="$(run_install_script_stubbed "$script" "$all" ONLY_STUBS=1 FAKE_FZF_VERSION=0.48.0 FAKE_SHELDON_VERSION=0.7.4 FAKE_ZSH_VERSION=5.8.1)"
    [[ "$out" != *"upgrade"* && "$out" == *"exit=0"* ]] || { good=false; echo "    at minimum: $out"; }
    # old sheldon without brew: reinstalled with its own installer (cargo here), before `sheldon lock`
    out="$(run_install_script_stubbed "$script" "curl cargo git zsh fzf starship sheldon" ONLY_STUBS=1 FAKE_SHELDON_VERSION=0.6.6)"
    [[ "$out" == *"cargo install --locked sheldon@"*"sheldon"*"lock"* && "$out" == *"exit=1"* ]] || { good=false; echo "    old sheldon: $out"; }
    # old zsh: upgraded through the package manager; no other way, so still old -> exit 1
    out="$(run_install_script_stubbed "$script" "$all" ONLY_STUBS=1 FAKE_ZSH_VERSION=5.3)"
    [[ "$out" == *"brew upgrade zsh"* && "$out" == *"exit=1"* ]] || { good=false; echo "    old zsh: $out"; }
    out="$(run_install_script_stubbed "$script" "$all" ONLY_STUBS=1 FAKE_ZSH_VERSION=5.3 FAKE_UPGRADE_FIXES=zsh)"
    [[ "$out" == *"brew upgrade zsh"* && "$out" == *"exit=0"* ]] || { good=false; echo "    old zsh, fixed by upgrade: $out"; }
    # a skipped tool is not version-checked
    out="$(run_install_script_stubbed "$script" "$all" ONLY_STUBS=1 FAKE_FZF_VERSION=0.44.1 ZSH_TOOLS_SKIP=fzf)"
    [[ "$out" != *"upgrade"* && "$out" != *"junegunn"* && "$out" == *"exit=0"* ]] || { good=false; echo "    skipped: $out"; }
    # one machine can change a minimum from its install.local.sh
    local cfg; cfg="$(mktemp -d)"; mkdir -p "$cfg/dot_files"
    echo 'MIN_VERSION_fzf=0.40.0' > "$cfg/dot_files/install.local.sh"
    out="$(run_install_script_stubbed "$script" "$all" ONLY_STUBS=1 FAKE_FZF_VERSION=0.44.1 XDG_CONFIG_HOME="$cfg")"
    [[ "$out" != *"upgrade"* && "$out" == *"exit=0"* ]] || { good=false; echo "    local override: $out"; }
    rm -rf "$cfg"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_libraries_command_sequence() {
    local desc="install_libraries.sh: macOS uses brew, Linux uses apt; unsupported OS exits non-zero before installing anything"
    local stubs="sudo apt-get apt-add-repository apt-cache curl unzip git mise cargo pip nvim gpg dpkg lsb_release tee uname brew"
    local out good=true
    out="$(run_install_script_stubbed "$SCRIPTS_DIR/install_libraries.sh" "$stubs" FAKE_OS=Darwin)"
    [[ "$out" == *"brew install curl unzip git zsh"*"shellcheck"* && "$out" != *"apt-get"* && "$out" == *"mise use --global go@latest"* \
        && "$out" == *"mise use --global actionlint@latest"* && "$out" == *"exit=0"* ]] || good=false
    out="$(run_install_script_stubbed "$SCRIPTS_DIR/install_libraries.sh" "$stubs" FAKE_OS=Linux FAKE_REL=6.1.0-generic)"
    [[ "$out" == *"mise use --global poetry@latest"* && "$out" == *"pip install pynvim"* && "$out" == *"exit=0"* ]] || good=false
    out="$(run_install_script_stubbed "$SCRIPTS_DIR/install_libraries.sh" "$stubs" FAKE_OS=FreeBSD)"
    [[ "$out" == "exit=1" ]] || good=false
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_libraries_macos_extras() {
    local desc="install_libraries.sh: the macos step installs GNU tools and Alacritty on macOS only, skips an existing Alacritty, is skippable, and finds or installs Homebrew itself"
    local script="$SCRIPTS_DIR/install_libraries.sh" out good=true
    local stubs="sudo apt-get apt-add-repository apt-cache curl unzip git mise cargo pip nvim gpg dpkg lsb_release tee uname brew"
    out="$(run_install_script_stubbed "$script" "$stubs" FAKE_OS=Darwin)"
    [[ "$out" == *"brew install coreutils gnu-sed grep findutils"* && "$out" == *"brew install --cask alacritty"* \
        && "$out" == *"exit=0"* ]] || { good=false; echo "    darwin: $out"; }
    out="$(run_install_script_stubbed "$script" "$stubs alacritty" FAKE_OS=Darwin)"
    [[ "$out" != *"--cask alacritty"* && "$out" == *"exit=0"* ]] || { good=false; echo "    existing alacritty: $out"; }
    out="$(run_install_script_stubbed "$script" "$stubs" FAKE_OS=Darwin LIBRARIES_SKIP=macos)"
    [[ "$out" != *"gnu-sed"* && "$out" != *"--cask alacritty"* ]] || { good=false; echo "    skip: $out"; }
    # Homebrew itself: found at a known prefix when it is not on PATH (no
    # installer run), installed with the official installer when it is nowhere
    local fake; fake="$(mktemp -d)"; mkdir -p "$fake/bin"
    printf '#!/bin/sh\n[ "$1" = shellenv ] && echo "export PATH=\\"%s/bin:\\$PATH\\"" || echo "brew $*" >> "$LOG"\n' "$fake" > "$fake/bin/brew"
    chmod +x "$fake/bin/brew"
    out="$(run_install_script_stubbed "$script" "${stubs/ brew/}" FAKE_OS=Darwin HOMEBREW_PREFIXES="$fake")"
    [[ "$out" != *"Homebrew/install"* && "$out" == *"brew install coreutils gnu-sed grep findutils"* && "$out" == *"brew install --cask"* && "$out" == *"exit=0"* ]] \
        || { good=false; echo "    brew off PATH: $out"; }
    out="$(run_install_script_stubbed "$script" "${stubs/ brew/}" FAKE_OS=Darwin HOMEBREW_PREFIXES="$fake/none")"
    [[ "$out" == *"Homebrew/install/HEAD/install.sh"* && "$out" == *"exit=1"* ]] || { good=false; echo "    no brew: $out"; }
    rm -rf "$fake"
    out="$(run_install_script_stubbed "$script" "$stubs" FAKE_OS=Linux)"
    [[ "$out" != *"gnu-sed"* && "$out" != *"--cask"* && "$out" == *"exit=0"* ]] || { good=false; echo "    linux: $out"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_win32yank_verifies_checksum() {
    local desc="install_libraries.sh: win32yank comes from a pinned release and is installed only when its sha256 matches"
    local script="$SCRIPTS_DIR/install_libraries.sh" good=true fixture out want
    fixture="$(mktemp -d)"
    printf 'archive' > "$fixture/payload"
    want="$(sha256_of "$fixture/payload")"
    # Not named `work`: bash scoping is dynamic, so install_win32yank's local
    # of that name would shadow it inside the stubs.
    # $1=expected checksum; prints the function's output, then its exit status
    run_win32yank() (
        export HOME="$fixture/home"
        # shellcheck source=/dev/null
        source "$script"
        set +e
        # shellcheck disable=SC2034  # read by install_win32yank
        IS_WSL=true WIN32YANK_SHA256="$1"
        have() { return 1; }
        curl() {
            local a prev=""
            for a in "$@"; do
                [[ "$prev" == -o ]] && cp "$fixture/payload" "$a"
                prev="$a"; echo "$a" >> "$fixture/args"
            done
        }
        unzip() { printf 'binary'; }
        install_win32yank 2>&1
        echo "exit=$?"
    )
    local exe="$fixture/home/.local/bin/win32yank.exe"
    out="$(run_win32yank 0000)"
    [[ "$out" == *"checksum"*"exit=1"* && ! -e "$exe" ]] || { good=false; echo "    mismatch must not install: $out"; }
    out="$(run_win32yank "$want")"
    [[ "$out" == "exit=0" && -x "$exe" && "$(<"$exe")" == binary ]] || { good=false; echo "    match should install: $out"; }
    ! grep -q '/releases/latest/' "$fixture/args" || { good=false; echo "    URL is not pinned"; }
    grep -qE '^WIN32YANK_SHA256=[0-9a-f]{64}$' "$script" || { good=false; echo "    no pinned sha256 in the script"; }
    rm -rf "$fixture"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_workflows_least_privilege_and_pinned() {
    local desc="workflows: read-only token, actions pinned to a commit SHA and updated by Dependabot, checkout keeps no credentials"
    local dir="$SCRIPTS_DIR/../.github" good=true f line
    local pinned='uses: [^@]+@[0-9a-f]{40} # v[0-9]'
    for f in "$dir"/workflows/*.yml; do
        grep -q '^  contents: read$' <<< "$(grep -A1 '^permissions:$' "$f")" || { good=false; echo "    no read-only permissions: ${f##*/}"; }
        while IFS= read -r line; do
            [[ "$line" =~ $pinned ]] || { good=false; echo "    not pinned in ${f##*/}: $line"; }
        done < <(grep -E '^[[:space:]]*(- )?uses:' "$f")
        [[ "$(grep -c 'actions/checkout@' "$f")" == "$(grep -c 'persist-credentials: false' "$f")" ]] || { good=false; echo "    checkout keeps credentials: ${f##*/}"; }
    done
    grep -q 'package-ecosystem: github-actions' "$dir/dependabot.yml" 2>/dev/null || { good=false; echo "    no Dependabot config for actions"; }
    # both zsh workflows must run when any file the shell reads changes
    for f in "$dir"/workflows/zsh-*.yml; do
        for line in .zshrc .zshenv; do
            [[ "$(grep -c -- "- '$line'" "$f")" == 2 ]] || { good=false; echo "    ${f##*/} does not trigger on $line"; }
        done
    done
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_starship_session_format_lib() {
    local desc="session_format.sh: ini_value/ini_section parse INI text; session_print_remaining formats countdown and expiry"
    local lib="$SCRIPTS_DIR/../.config/starship/lib/session_format.sh" good=true
    local text=$'[a]\nrole =  Admin  \nid=1\n[b]\nrole = Other\n'
    [[ "$(source "$lib"; ini_section '[a]' <<< "$text" | ini_value '^role')" == "Admin" ]] || good=false
    [[ "$(source "$lib"; ini_section '[b]' <<< "$text" | ini_value '^role')" == "Other" ]] || good=false
    [[ -z "$(source "$lib"; ini_section '[missing]' <<< "$text")" ]] || good=false
    [[ "$(source "$lib"; ini_value '^[ \t]*id[ \t]*=' <<< "$text")" == "1" ]] || good=false
    [[ "$(source "$lib"; session_print_remaining dev $(( $(date +%s) - 10 )))" == " dev expired" ]] || good=false
    [[ "$(source "$lib"; session_print_remaining dev $(( $(date +%s) + 3*3600 + 25*60 + 30 )))" == " dev 3H 25m" ]] || good=false
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_shellcheck_clean() {
    local desc="shellcheck reports no warnings or errors across the repo's bash scripts"
    if ! command -v shellcheck >/dev/null 2>&1; then ok "$desc (skipped: shellcheck not installed)"; return; fi
    local root="$SCRIPTS_DIR/.." out
    if out="$(cd "$root" && shellcheck -S warning scripts/*.sh scripts/lib/*.sh scripts/tests/*.sh claude/*.sh claude/scripts/pyrun .config/starship/*.sh .config/starship/lib/*.sh .config/git/hooks/* 2>&1)"; then
        ok "$desc"
    else
        fail "$desc"; echo "$out" | head -20
    fi
}


# --- work/personal portability ---

test_git_config_is_identity_free() {
    local desc="shared git config carries no identity, signing, or credential-helper settings"
    local f="$SCRIPTS_DIR/../.config/git/config" good=true
    [[ -f "$f" ]] || { fail "$desc (missing $f)"; return; }
    grep -qE '^[[:space:]]*(name|email|signingkey|gpgsign|helper|format)[[:space:]]*=' "$f" && good=false
    grep -qE '^\[(user|gpg|credential|commit)' "$f" && good=false
    grep -qE '/home/|/Users/' "$f" && good=false
    git config --file "$f" --list >/dev/null 2>&1 || good=false
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_git_config_loses_to_home_gitconfig() {
    local desc="HOME/.gitconfig identity coexists with the shared XDG git config (identity from .gitconfig, shared settings from XDG)"
    local work; work="$(mktemp -d)"
    mkdir -p "$work/home/.config/git"
    cp "$SCRIPTS_DIR/../.config/git/config" "$work/home/.config/git/config"
    printf '[user]\n  email = work@example.com\n[pull]\n  rebase = false\n' > "$work/home/.gitconfig"
    local email rebase branch
    email="$(HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" GIT_CONFIG_NOSYSTEM=1 git -C "$work" config user.email)"
    rebase="$(HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" GIT_CONFIG_NOSYSTEM=1 git -C "$work" config pull.rebase)"
    branch="$(HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" GIT_CONFIG_NOSYSTEM=1 git -C "$work" config init.defaultBranch)"
    if [[ "$email" == "work@example.com" && "$rebase" == "false" && "$branch" == "main" ]]; then
        ok "$desc"
    else
        fail "$desc (email=$email rebase=$rebase branch=$branch)"
    fi
    rm -rf "$work"
}

test_git_config_synced_both_ways() {
    local desc="git config, global ignore and hooks reach \$HOME (hooks executable, other ~/.config/git files kept, SYNC_SKIP=git skips them); sync_here pulls them back and tolerates their absence"
    local work good=true h f; work="$(mktemp -d)"
    _sync_fake_linux "$work"
    h="$work/home"
    mkdir -p "$h/.config/git/hooks"
    echo "keep me" > "$h/.config/git/attributes"
    echo "stale" > "$h/.config/git/hooks/old-hook"
    env PATH="$work/bin:$PATH" HOME="$h" XDG_CONFIG_HOME="$work/cfg" SYNC_SKIP= bash "$SCRIPTS_DIR/sync_to_host.sh" --yes >/dev/null 2>&1
    for f in config ignore hooks/_lib.sh hooks/_passthrough hooks/pre-commit hooks/pre-push hooks/commit-msg; do
        cmp -s "$SCRIPTS_DIR/../.config/git/$f" "$h/.config/git/$f" || { good=false; echo "    $f not synced"; }
    done
    [[ -x "$h/.config/git/hooks/pre-commit" && -x "$h/.config/git/hooks/pre-push" && -x "$h/.config/git/hooks/_passthrough" ]] || { good=false; echo "    hooks not executable"; }
    [[ "$(readlink "$h/.config/git/hooks/commit-msg")" == _passthrough ]] || { good=false; echo "    commit-msg is not a link to _passthrough"; }
    [[ -f "$h/.config/git/attributes" ]] || { good=false; echo "    a file outside hooks/ was deleted"; }
    [[ ! -e "$h/.config/git/hooks/old-hook" ]] || { good=false; echo "    hooks/ not converged onto the repo's"; }

    mkdir -p "$work/skip"
    env PATH="$work/bin:$PATH" HOME="$work/skip" XDG_CONFIG_HOME="$work/cfg" SYNC_SKIP=git bash "$SCRIPTS_DIR/sync_to_host.sh" --yes >/dev/null 2>&1
    [[ ! -e "$work/skip/.config/git" ]] || { good=false; echo "    SYNC_SKIP=git still wrote ~/.config/git"; }

    # HOME -> repo on a copy: an edited hook comes back; a host with no
    # ignore/hooks (synced before they existed) leaves the repo's in place
    local repo="$work/repo"; mkdir -p "$repo"
    cp -R "$SCRIPTS_DIR" "$repo/scripts"; cp -R "$SCRIPTS_DIR/../.config" "$repo/.config"
    echo "# edited on host" >> "$h/.config/git/hooks/pre-push"
    env PATH="$work/bin:$PATH" HOME="$h" XDG_CONFIG_HOME="$work/cfg" SYNC_SKIP=claude bash "$repo/scripts/sync_here.sh" --yes >/dev/null 2>&1
    grep -q '# edited on host' "$repo/.config/git/hooks/pre-push" || { good=false; echo "    edited hook not pulled back"; }
    rm -rf "$h/.config/git/ignore" "$h/.config/git/hooks"
    env PATH="$work/bin:$PATH" HOME="$h" XDG_CONFIG_HOME="$work/cfg" SYNC_SKIP=claude bash "$repo/scripts/sync_here.sh" --yes >/dev/null 2>&1
    [[ -f "$repo/.config/git/ignore" && -f "$repo/.config/git/hooks/pre-commit" ]] || { good=false; echo "    sync_here removed the repo's ignore/hooks when the host had none"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_git_config_sets_hooks_path() {
    local desc="the shared git config points core.hooksPath at ~/.config/git/hooks, and git reads ~/.config/git/ignore as the global gitignore"
    local work good=true got; work="$(mktemp -d)"
    mkdir -p "$work/home/.config/git" "$work/repo"
    cp "$SCRIPTS_DIR/../.config/git/config" "$SCRIPTS_DIR/../.config/git/ignore" "$work/home/.config/git/"
    git -C "$work/repo" init -q
    got="$(cd "$work/repo" && env -u XDG_CONFIG_HOME -u GIT_CONFIG_GLOBAL HOME="$work/home" GIT_CONFIG_NOSYSTEM=1 git config --path core.hooksPath)"
    [[ "$got" == "$work/home/.config/git/hooks" ]] || { good=false; echo "    core.hooksPath = $got"; }
    touch "$work/repo/.env"
    (cd "$work/repo" && env -u XDG_CONFIG_HOME -u GIT_CONFIG_GLOBAL HOME="$work/home" GIT_CONFIG_NOSYSTEM=1 git check-ignore -q .env) || { good=false; echo "    global ignore not read"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_tmux_local_include() {
    local desc=".tmux.conf sources ~/.tmux.conf.local quietly before TPM, and it is gitignored"
    local f="$SCRIPTS_DIR/../.tmux.conf" good=true
    local l_inc l_tpm
    l_inc="$(grep -n '^source-file -q ~/.tmux.conf.local$' "$f" | cut -d: -f1)"
    l_tpm="$(grep -n "^run '~/.tmux/plugins/tpm/tpm'" "$f" | cut -d: -f1)"
    [[ -n "$l_inc" && -n "$l_tpm" && "$l_inc" -lt "$l_tpm" ]] || good=false
    grep -q '^\.tmux\.conf\.local$' "$SCRIPTS_DIR/../.gitignore" || good=false
    if command -v tmux >/dev/null 2>&1; then
        local work; work="$(mktemp -d)"
        # Absent local file: must parse cleanly. Present: its setting must apply.
        grep -v '^run ' "$f" > "$work/t.conf"
        if HOME="$work" tmux -L "dfltest$$" -f "$work/t.conf" start-server \; show -g history-limit >/dev/null 2>&1; then :; else good=false; fi
        echo 'set -g history-limit 4242' > "$work/.tmux.conf.local"
        local got
        got="$(HOME="$work" tmux -L "dfltest$$" -f "$work/t.conf" start-server \; show -gv history-limit 2>/dev/null)"
        [[ "$got" == "4242" ]] || good=false
        tmux -L "dfltest$$" kill-server >/dev/null 2>&1
        rm -rf "$work"
    fi
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_nvim_local_plugins_override() {
    local desc="local.plugins import is optional and works (merged by plugin name)"
    if ! command -v nvim >/dev/null 2>&1; then ok "$desc (skipped: nvim not installed)"; return; fi
    local work; work="$(mktemp -d)"
    mkdir -p "$work/cfg/nvim"
    rsync -a --exclude=lazy-lock.json "$SCRIPTS_DIR/../.config/nvim/" "$work/cfg/nvim/"
    local probe='lua local p=require("lazy.core.config").plugins["flash.nvim"]; io.stdout:write(tostring(p~=nil and p.enabled~=false))'
    local before after good=true
    # Absent local/plugins: flash is enabled and startup is clean.
    before="$(XDG_CONFIG_HOME="$work/cfg" timeout 90 nvim --headless -c "$probe" -c qa 2>&1 | tail -1)"
    [[ "$before" == *true ]] || good=false
    # local.plugins present -> imported and merged by name.
    mkdir -p "$work/cfg/nvim/lua/local/plugins"
    echo 'return {{ "folke/flash.nvim", enabled = false }}' > "$work/cfg/nvim/lua/local/plugins/w.lua"
    after="$(XDG_CONFIG_HOME="$work/cfg" timeout 90 nvim --headless -c "$probe" -c qa 2>&1 | tail -1)"
    [[ "$after" == *false ]] || good=false
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc (before=$before after=$after)"; fi
}


# --- Claude Code user-scope sync + portfolio opt-out ---

# Octal file mode, GNU or BSD stat.
fmode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

test_claude_statusline_merge() {
    local desc="merge_claude_statusline sets only statusLine: other keys kept, mode kept, backup made, idempotent, safe on bad input"
    local work; work="$(mktemp -d)"
    local lib="$SCRIPTS_DIR/lib/sync_common.sh" frag="$SCRIPTS_DIR/../claude/statusline.json" good=true
    local s="$work/home/.claude/settings.json"
    mkdir -p "$work/home/.claude"
    printf '{"permissions":{"allow":["Bash(ls:*)"]},"model":"x","statusLine":{"type":"command","command":"old"},"enabledPlugins":{"a":true}}\n' > "$s"
    chmod 600 "$s"
    local out
    out="$(HOME="$work/home" bash -c 'source "$1"; merge_claude_statusline "$2" "$3"' _ "$lib" "$frag" "$s" 2>&1)" || { good=false; echo "    merge failed: $out"; }
    jq -e '.statusLine.command == "bash ~/.claude/statusline-command.sh" and .statusLine.refreshInterval == 60 and .permissions.allow[0] == "Bash(ls:*)" and .model == "x" and .enabledPlugins.a == true' "$s" >/dev/null 2>&1 || { good=false; echo "    merged content wrong"; }
    [[ "$(fmode "$s")" == "600" ]] || { good=false; echo "    mode changed to $(fmode "$s")"; }
    local bk; bk="$(find "$work/home/.dotfiles-sync-backup" -name settings.json 2>/dev/null | head -1)"
    [[ -n "$bk" && "$(jq -r .statusLine.command "$bk")" == "old" ]] || { good=false; echo "    backup missing/wrong"; }
    # Second run: no rewrite.
    local before; before="$(cksum < "$s")"
    out="$(HOME="$work/home" bash -c 'source "$1"; merge_claude_statusline "$2" "$3"' _ "$lib" "$frag" "$s" 2>&1)"
    [[ "$out" == *"already up to date"* && "$(cksum < "$s")" == "$before" ]] || { good=false; echo "    not idempotent: $out"; }

    # Missing settings.json: created with statusLine only, private mode.
    local s2="$work/new/.claude/settings.json"
    HOME="$work/home" bash -c 'source "$1"; merge_claude_statusline "$2" "$3"' _ "$lib" "$frag" "$s2" >/dev/null 2>&1
    [[ "$(jq -c 'keys' "$s2" 2>/dev/null)" == '["statusLine"]' && "$(fmode "$s2")" == "600" ]] || { good=false; echo "    create-from-scratch wrong"; }

    # Invalid JSON: refused, file untouched.
    local s3="$work/bad.json"; printf '{oops' > "$s3"
    if HOME="$work/home" bash -c 'source "$1"; merge_claude_statusline "$2" "$3"' _ "$lib" "$frag" "$s3" >/dev/null 2>&1 || [[ "$(<"$s3")" != "{oops" ]]; then good=false; echo "    invalid JSON not refused"; fi

    # Dry-run: nothing written.
    local s4="$work/dry.json"; printf '{"model":"x"}\n' > "$s4"
    HOME="$work/home" bash -c 'source "$1"; DRY_RUN=true; merge_claude_statusline "$2" "$3"' _ "$lib" "$frag" "$s4" >/dev/null 2>&1
    [[ "$(jq -c . "$s4")" == '{"model":"x"}' ]] || { good=false; echo "    dry-run modified the file"; }

    # No jq on PATH: fails cleanly, file untouched.
    if HOME="$work/home" PATH=/nonexistent bash -c 'source "$1"; merge_claude_statusline "$2" "$3"' _ "$lib" "$frag" "$s4" >/dev/null 2>&1; then good=false; echo "    expected failure without jq"; fi
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_claude_statusline_extract() {
    local desc="extract_claude_statusline copies only statusLine into the repo (no other settings.json content can leak); skips when absent"
    local work; work="$(mktemp -d)"
    local lib="$SCRIPTS_DIR/lib/sync_common.sh" good=true
    local s="$work/settings.json" f="$work/statusline.json"
    printf '{"statusLine":{"type":"command","command":"c"},"env":{"TOKEN":"supersecret"},"permissions":{"allow":["x"]}}\n' > "$s"
    HOME="$work" bash -c 'source "$1"; extract_claude_statusline "$2" "$3"' _ "$lib" "$s" "$f" >/dev/null 2>&1
    [[ "$(jq -c 'keys' "$f" 2>/dev/null)" == '["statusLine"]' && "$(jq -r .statusLine.command "$f")" == "c" ]] || { good=false; echo "    fragment wrong"; }
    ! grep -q 'supersecret\|permissions' "$f" || { good=false; echo "    non-statusLine content leaked"; }
    local out
    out="$(HOME="$work" bash -c 'source "$1"; extract_claude_statusline "$2" "$3"' _ "$lib" "$s" "$f" 2>&1)"
    [[ "$out" == *"already up to date"* ]] || { good=false; echo "    not idempotent: $out"; }
    # No statusLine / no file: rc 2 (skip), fragment untouched.
    printf '{"model":"x"}\n' > "$s"
    local before rc; before="$(cksum < "$f")"
    HOME="$work" bash -c 'source "$1"; extract_claude_statusline "$2" "$3"' _ "$lib" "$s" "$f" >/dev/null 2>&1; rc=$?
    [[ "$rc" -eq 2 && "$(cksum < "$f")" == "$before" ]] || { good=false; echo "    absent statusLine not skipped (rc=$rc)"; }
    HOME="$work" bash -c 'source "$1"; extract_claude_statusline "$2" "$3"' _ "$lib" "$work/none.json" "$f" >/dev/null 2>&1; rc=$?
    [[ "$rc" -eq 2 ]] || { good=false; echo "    missing settings.json not skipped (rc=$rc)"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_claude_sync_round_trip() {
    local desc="sync_to_host.sh -> \$HOME/.claude and sync_here.sh -> repo round-trip CLAUDE.md, statusline script and statusLine; modes pinned; settings.json otherwise untouched"
    local work; work="$(mktemp -d)"
    local repo="$work/repo" good=true
    mkdir -p "$repo" "$work/home/.claude"
    cp -R "$SCRIPTS_DIR/../claude" "$repo/claude"
    printf '{"permissions":{"allow":["keep-me"]}}\n' > "$work/home/.claude/settings.json"

    local out
    out="$(
        export HOME="$work/home"
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_to_host.sh --yes >/dev/null
        # shellcheck disable=SC2034  # read by sync_claude_config
        REPO_DIR="$repo"
        sync_claude_config >/dev/null 2>&1
        echo "$FAILURES"
    )"
    [[ "$out" == "0" ]] || { good=false; echo "    sync_to_host reported failures: $out"; }
    cmp -s "$repo/claude/CLAUDE.md" "$work/home/.claude/CLAUDE.md" || { good=false; echo "    CLAUDE.md not copied"; }
    cmp -s "$repo/claude/scripts/usage_report.py" "$work/home/.claude/scripts/usage_report.py" || { good=false; echo "    usage_report.py not copied"; }
    cmp -s "$repo/claude/skills/usage-tuning/SKILL.md" "$work/home/.claude/skills/usage-tuning/SKILL.md" || { good=false; echo "    usage-tuning SKILL.md not copied"; }
    [[ "$(fmode "$work/home/.claude/scripts/usage_report.py")" == "755" && "$(fmode "$work/home/.claude/skills/usage-tuning/SKILL.md")" == "644" ]] || { good=false; echo "    usage-tuning host modes not pinned"; }
    [[ ! -e "$work/home/.claude/usage-tuning.json" ]] || { good=false; echo "    per-machine usage-tuning.json must not be created"; }
    [[ "$(fmode "$work/home/.claude/statusline-command.sh")" == "755" && "$(fmode "$work/home/.claude/CLAUDE.md")" == "644" ]] || { good=false; echo "    host modes not pinned"; }
    jq -e '.permissions.allow[0] == "keep-me" and (.statusLine.command | test("statusline-command.sh"))' "$work/home/.claude/settings.json" >/dev/null 2>&1 || { good=false; echo "    settings.json merge wrong"; }

    # Host-side edits (with sloppy modes) come back into a different repo copy.
    local repo2="$work/repo2"; cp -R "$repo" "$repo2"
    echo "# edited on host" >> "$work/home/.claude/CLAUDE.md"; chmod 777 "$work/home/.claude/CLAUDE.md"
    jq '.statusLine.command = "bash ~/.claude/statusline-command.sh --v2" | .env.TOKEN = "supersecret"' "$work/home/.claude/settings.json" > "$work/t" && mv "$work/t" "$work/home/.claude/settings.json"
    out="$(
        export HOME="$work/home"
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_here.sh --yes >/dev/null
        # shellcheck disable=SC2034  # read by pull_claude_config
        REPO_DIR="$repo2"
        pull_claude_config >/dev/null 2>&1
        echo "$FAILURES"
    )"
    [[ "$out" == "0" ]] || { good=false; echo "    sync_here reported failures: $out"; }
    grep -q '# edited on host' "$repo2/claude/CLAUDE.md" || { good=false; echo "    CLAUDE.md not pulled"; }
    echo '{"sources":{"X":{"claude_dir":"/personal/path"}}}' > "$work/home/.claude/usage-tuning.json"
    [[ "$(fmode "$repo2/claude/CLAUDE.md")" == "644" && "$(fmode "$repo2/claude/statusline-command.sh")" == "755" ]] || { good=false; echo "    repo modes leaked from host"; }
    grep -q -- '--v2' "$repo2/claude/statusline.json" || { good=false; echo "    statusLine not pulled"; }
    ! grep -rq 'supersecret\|keep-me' "$repo2/claude" || { good=false; echo "    settings.json content leaked into repo"; }
    ! grep -rq '/personal/path' "$repo2/claude" || { good=false; echo "    usage-tuning.json content leaked into repo"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_claude_hagent_sync() {
    local desc="hagent: script, command link, skill, units (Linux only) and herdr's own skill reach \$HOME; dry run writes nothing; a foreign file at the link is kept; sync_here pulls back only repo files"
    local work; work="$(mktemp -d)"
    local repo="$work/repo" good=true bin="$work/bin" home clean_path="" d out
    mkdir -p "$repo" "$bin"
    cp -R "$SCRIPTS_DIR/../claude" "$repo/claude"
    printf '#!/bin/sh\n[ "$1" = --skill ] && echo "herdr skill text"\n' > "$bin/herdr"
    chmod +x "$bin/herdr"
    local -a dirs; IFS=: read -r -a dirs <<< "$PATH"
    for d in "${dirs[@]}"; do [[ -x "$d/herdr" ]] || clean_path+="${clean_path:+:}$d"; done

    # push HOME PATH OS [--dry-run]: run sync_claude_config, print FAILURES
    push() (
        export HOME="$1" PATH="$2"; local os="$3"; shift 3
        mkdir -p "$HOME"
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_to_host.sh --yes "$@" >/dev/null
        # shellcheck disable=SC2034  # read by sync_claude_config
        REPO_DIR="$repo" OS="$os"
        sync_claude_config >/dev/null 2>&1
        echo "$FAILURES"
    )
    local units=.config/systemd/user skill=.claude/skills/herdr-agents/SKILL.md

    home="$work/linux"
    out="$(push "$home" "$bin:$clean_path" Linux)"
    [[ "$out" == "0" ]] || { good=false; echo "    Linux sync reported failures: $out"; }
    cmp -s "$repo/claude/scripts/hagent.py" "$home/.claude/scripts/hagent.py" && [[ "$(fmode "$home/.claude/scripts/hagent.py")" == "755" ]] || { good=false; echo "    hagent.py missing or not 755"; }
    cmp -s "$repo/claude/scripts/pyrun" "$home/.claude/scripts/pyrun" && [[ "$(fmode "$home/.claude/scripts/pyrun")" == "755" ]] || { good=false; echo "    pyrun missing or not 755"; }
    [[ -L "$home/.local/bin/hagent" && "$(readlink "$home/.local/bin/hagent")" == "$home/.claude/scripts/hagent.py" ]] || { good=false; echo "    ~/.local/bin/hagent is not a link to the script"; }
    cmp -s "$repo/claude/skills/herdr-agents/SKILL.md" "$home/$skill" && [[ "$(fmode "$home/$skill")" == "644" ]] || { good=false; echo "    herdr-agents skill missing or not 644"; }
    cmp -s "$repo/claude/systemd/hagent-clean.service" "$home/$units/hagent-clean.service" && cmp -s "$repo/claude/systemd/hagent-clean.timer" "$home/$units/hagent-clean.timer" || { good=false; echo "    systemd units missing"; }
    [[ "$(cat "$home/.claude/skills/herdr/SKILL.md" 2>/dev/null)" == "herdr skill text" && "$(fmode "$home/.claude/skills/herdr/SKILL.md")" == "644" ]] || { good=false; echo "    herdr skill not generated"; }
    [[ ! -e "$home/.claude/hagent.json" ]] || { good=false; echo "    per-machine hagent.json must not be created"; }
    out="$(push "$home" "$bin:$clean_path" Linux)"
    [[ "$out" == "0" ]] || { good=false; echo "    second sync reported failures: $out"; }

    home="$work/mac"
    out="$(push "$home" "$clean_path" Darwin)"
    [[ "$out" == "0" ]] || { good=false; echo "    sync without herdr reported failures: $out"; }
    [[ -L "$home/.local/bin/hagent" && ! -e "$home/$units" && ! -e "$home/.claude/skills/herdr" ]] || { good=false; echo "    non-Linux / no-herdr run wrote units or a herdr skill"; }

    home="$work/dry"
    # (the failure count is not checked: rsync --dry-run fails on any target
    # whose parent directory does not exist yet, for every synced file)
    push "$home" "$bin:$clean_path" Linux --dry-run >/dev/null
    [[ -z "$(find "$home" -mindepth 1 2>/dev/null)" ]] || { good=false; echo "    dry run wrote: $(find "$home" -mindepth 1 | head -5)"; }

    home="$work/taken"; mkdir -p "$home/.local/bin"; echo mine > "$home/.local/bin/hagent"
    out="$(push "$home" "$bin:$clean_path" Linux)"
    [[ "$out" == "1" && ! -L "$home/.local/bin/hagent" && "$(cat "$home/.local/bin/hagent")" == "mine" ]] || { good=false; echo "    existing file at the link path: failures=$out"; }

    home="$work/linux"
    local repo2="$work/repo2"; cp -R "$repo" "$repo2"
    for d in .claude/scripts/hagent.py .claude/scripts/pyrun "$skill" "$units/hagent-clean.service" "$units/hagent-clean.timer" .claude/skills/herdr/SKILL.md; do
        echo "# edited on host" >> "$home/$d"; chmod 600 "$home/$d"
    done
    echo '{"roots":["/personal/path"]}' > "$home/.claude/hagent.json"
    out="$(
        export HOME="$home"
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_here.sh --yes >/dev/null
        # shellcheck disable=SC2034  # read by pull_claude_config
        REPO_DIR="$repo2"
        pull_claude_config >/dev/null 2>&1
        echo "$FAILURES"
    )"
    [[ "$out" == "0" ]] || { good=false; echo "    sync_here reported failures: $out"; }
    for d in scripts/hagent.py scripts/pyrun skills/herdr-agents/SKILL.md systemd/hagent-clean.service systemd/hagent-clean.timer; do
        grep -q '# edited on host' "$repo2/claude/$d" || { good=false; echo "    claude/$d not pulled"; }
    done
    [[ "$(fmode "$repo2/claude/scripts/hagent.py")" == "755" && "$(fmode "$repo2/claude/scripts/pyrun")" == "755" && "$(fmode "$repo2/claude/skills/herdr-agents/SKILL.md")" == "644" && "$(fmode "$repo2/claude/systemd/hagent-clean.timer")" == "644" ]] || { good=false; echo "    repo modes leaked from host"; }
    [[ ! -e "$repo2/claude/skills/herdr" ]] && ! grep -rq '/personal/path' "$repo2/claude" || { good=false; echo "    herdr skill or hagent.json leaked into repo"; }
    unset -f push
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_claude_git_guard_sync() {
    local desc="hooks: git_guard and lint_on_edit reach \$HOME as 755; dry run and SYNC_SKIP=claude write nothing; sync_here pulls back the scripts but not their per-machine settings or other hooks"
    local work; work="$(mktemp -d)"
    local repo="$work/repo" good=true home="$work/home" hook=.claude/hooks/git_guard.py
    mkdir -p "$repo" "$home"
    cp -R "$SCRIPTS_DIR/../claude" "$repo/claude"

    # push HOME [--dry-run]: run sync_claude_config
    push() (
        export HOME="$1"; shift
        mkdir -p "$HOME"
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_to_host.sh --yes "$@" >/dev/null
        # shellcheck disable=SC2034  # read by sync_claude_config
        REPO_DIR="$repo" OS=Darwin
        sync_claude_config >/dev/null 2>&1
    )
    push "$work/dry" --dry-run
    [[ -z "$(find "$work/dry" -mindepth 1 2>/dev/null)" ]] || { good=false; echo "    dry run wrote files"; }

    push "$home"
    cmp -s "$repo/claude/hooks/git_guard.py" "$home/$hook" && [[ "$(fmode "$home/$hook")" == "755" ]] || { good=false; echo "    git_guard.py missing or not 755"; }
    cmp -s "$repo/claude/hooks/lint_on_edit.py" "$home/.claude/hooks/lint_on_edit.py" \
        && [[ "$(fmode "$home/.claude/hooks/lint_on_edit.py")" == "755" ]] || { good=false; echo "    lint_on_edit.py missing or not 755"; }
    [[ ! -e "$home/.claude/git-guard.json" && ! -e "$home/.claude/lint-on-edit.json" ]] || { good=false; echo "    per-machine hook settings must not be created"; }

    local skipped
    mkdir -p "$work/skip"
    skipped="$(cd "$SCRIPTS_DIR" && HOME="$work/skip" SYNC_SKIP=claude bash ./sync_to_host.sh --yes --dry-run 2>&1)"
    [[ "$skipped" != *git_guard* && "$skipped" != *lint_on_edit* ]] || { good=false; echo "    SYNC_SKIP=claude still handles the hooks"; }

    echo "# edited on host" >> "$home/$hook"; chmod 600 "$home/$hook"
    echo "# lint edited on host" >> "$home/.claude/hooks/lint_on_edit.py"; chmod 600 "$home/.claude/hooks/lint_on_edit.py"
    echo '{"personal_accounts":["github.com/someone-private"]}' > "$home/.claude/git-guard.json"
    echo '{"skip":["someone-private-linter"]}' > "$home/.claude/lint-on-edit.json"
    echo "# not ours" > "$home/.claude/hooks/other-hook.sh"
    local repo2="$work/repo2"; cp -R "$repo" "$repo2"
    (
        export HOME="$home"
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_here.sh --yes >/dev/null
        # shellcheck disable=SC2034  # read by pull_claude_config
        REPO_DIR="$repo2"
        pull_claude_config >/dev/null 2>&1
    )
    grep -q '# edited on host' "$repo2/claude/hooks/git_guard.py" 2>/dev/null || { good=false; echo "    claude/hooks/git_guard.py not pulled"; }
    [[ "$(fmode "$repo2/claude/hooks/git_guard.py")" == "755" ]] || { good=false; echo "    repo mode leaked from host"; }
    grep -q '# lint edited on host' "$repo2/claude/hooks/lint_on_edit.py" 2>/dev/null \
        && [[ "$(fmode "$repo2/claude/hooks/lint_on_edit.py")" == "755" ]] || { good=false; echo "    lint_on_edit.py not pulled as 755"; }
    [[ ! -e "$repo2/claude/hooks/other-hook.sh" ]] && ! grep -rq 'someone-private' "$repo2/claude" \
        || { good=false; echo "    another hook or git-guard.json leaked into repo"; }
    unset -f push
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_claude_work_machine_sync() {
    local desc="work machine: SYNC_SKIP=claude-md keeps CLAUDE.md out of both directions but installs the hooks; CLAUDE.local.md stays on the host; each unregistered hook is reported"
    local work; work="$(mktemp -d)"
    local repo="$work/repo" good=true home="$work/home" out
    mkdir -p "$repo" "$home/.claude"
    cp -R "$SCRIPTS_DIR/../claude" "$repo/claude"
    echo "employer rules" > "$home/.claude/CLAUDE.md"; chmod 600 "$home/.claude/CLAUDE.md"
    echo "work-only secret rule" > "$home/.claude/CLAUDE.local.md"

    # push SKIP: run sync_claude_config with that SYNC_SKIP, print its output
    push() (
        export HOME="$home" SYNC_SKIP="$1"
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_to_host.sh --yes >/dev/null
        # shellcheck disable=SC2034  # read by sync_claude_config
        REPO_DIR="$repo" OS=Darwin
        sync_claude_config 2>&1
    )
    out="$(push claude-md)"
    [[ "$(cat "$home/.claude/CLAUDE.md")" == "employer rules" && "$(fmode "$home/.claude/CLAUDE.md")" == "600" ]] \
        || { good=false; echo "    SYNC_SKIP=claude-md changed the host's CLAUDE.md"; }
    [[ -x "$home/.claude/hooks/git_guard.py" ]] || { good=false; echo "    SYNC_SKIP=claude-md also skipped the hook"; }
    [[ "$out" == *"git_guard is not registered"* && "$out" == *"lint_on_edit is not registered"* ]] \
        || { good=false; echo "    no warning without registered hooks"; }
    [[ "$out" == *'See "Lint on edit" in the README'* ]] || { good=false; echo "    lint warning does not point to its README section"; }
    # a mention outside hooks is not a registration
    echo '{"permissions":{"allow":["Bash(python3 git_guard.py)"]}}' > "$home/.claude/settings.json"
    [[ "$(push claude-md)" == *"git_guard is not registered"* ]] || { good=false; echo "    a permission entry counted as registration"; }
    echo '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"python3 ~/.claude/hooks/git_guard.py"}]}]}}' \
        > "$home/.claude/settings.json"
    out="$(push claude-md)"
    [[ "$out" != *"git_guard is not registered"* ]] || { good=false; echo "    warned although the hook is registered"; }
    # registered under the wrong event still counts as missing
    [[ "$out" == *"lint_on_edit is not registered"* ]] || { good=false; echo "    lint hook counted as registered without a PostToolUse entry"; }
    echo '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"python3 ~/.claude/hooks/lint_on_edit.py"}]}],"PostToolUse":[{"matcher":"Write|Edit","hooks":[{"type":"command","command":"python3 ~/.claude/hooks/lint_on_edit.py"}]}]}}' \
        > "$home/.claude/settings.json"
    out="$(push claude-md)"
    [[ "$out" != *"lint_on_edit is not registered"* && "$out" == *"git_guard is not registered"* ]] \
        || { good=false; echo "    registration checks mixed up the hooks or events"; }
    [[ "$out" == *"lint_on_edit is registered in $home/.claude/settings.json without claude/scripts/pyrun"* ]] \
        || { good=false; echo "    no warning for a hook registered without pyrun"; }
    echo '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"\"$HOME/.claude/scripts/pyrun\" --hook PreToolUse \"$HOME/.claude/hooks/git_guard.py\""}]}],"PostToolUse":[{"matcher":"Write|Edit","hooks":[{"type":"command","command":"\"$HOME/.claude/scripts/pyrun\" --hook PostToolUse \"$HOME/.claude/hooks/lint_on_edit.py\""}]}]}}' \
        > "$home/.claude/settings.json"
    out="$(push claude-md)"
    [[ "$out" == *"git_guard is registered in $home/.claude/settings.json without \"onFailure\": \"block\""* && "$out" != *"lint_on_edit is"* ]] \
        || { good=false; echo "    no onFailure warning for git_guard only: $out"; }
    echo '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"\"$HOME/.claude/scripts/pyrun\" --hook PreToolUse \"$HOME/.claude/hooks/git_guard.py\"","onFailure":"block","timeout":30}]}],"PostToolUse":[{"matcher":"Write|Edit","hooks":[{"type":"command","command":"\"$HOME/.claude/scripts/pyrun\" --hook PostToolUse \"$HOME/.claude/hooks/lint_on_edit.py\""}]}]}}' \
        > "$home/.claude/settings.json"
    out="$(push claude-md)"
    [[ "$out" != *"git_guard is"* && "$out" != *"lint_on_edit is"* ]] || { good=false; echo "    warned about hooks registered through pyrun: $out"; }
    (cd "$SCRIPTS_DIR" && HOME="$home" SYNC_SKIP=claude-md bash ./sync_to_host.sh --yes --dry-run >/dev/null 2>&1) \
        || { good=false; echo "    claude-md is not an accepted SYNC_SKIP name"; }

    # pull SKIP REPO: run pull_claude_config into REPO
    pull() (
        export HOME="$home" SYNC_SKIP="$1"
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_here.sh --yes >/dev/null
        # shellcheck disable=SC2034  # read by pull_claude_config
        REPO_DIR="$2"
        pull_claude_config >/dev/null 2>&1
    )
    local skipping="$work/skipping" pulling="$work/pulling"
    cp -R "$repo" "$skipping"; cp -R "$repo" "$pulling"
    pull claude-md "$skipping"
    cmp -s "$repo/claude/CLAUDE.md" "$skipping/claude/CLAUDE.md" || { good=false; echo "    the employer's CLAUDE.md reached the repo"; }
    pull "" "$pulling"
    grep -q 'employer rules' "$pulling/claude/CLAUDE.md" || { good=false; echo "    CLAUDE.md not pulled without the skip"; }
    ! grep -rq 'work-only secret rule' "$skipping/claude" "$pulling/claude" || { good=false; echo "    CLAUDE.local.md reached the repo"; }
    grep -qx '@~/.claude/CLAUDE.local.md' "$SCRIPTS_DIR/../claude/CLAUDE.md" || { good=false; echo "    CLAUDE.md does not import CLAUDE.local.md"; }
    unset -f push pull
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_claude_statusline_shows_effort() {
    local desc="statusline-command.sh: shows the session's effort level after the model (line 2), nothing when the input has none, and no escape codes from the input"
    local script="$SCRIPTS_DIR/../claude/statusline-command.sh" good=true work out plain
    work="$(mktemp -d)"
    # render JSON: line 2 with the color codes taken out
    render() { HOME="$work" XDG_CACHE_HOME="$work/cache" bash "$script" <<< "$1" | tail -1; }
    strip() { sed $'s/\033\\[[0-9;]*m//g'; }
    local base='"model":{"display_name":"Opus 5.5"},"context_window":{"context_window_size":1000000,"used_percentage":12},"workspace":{"current_dir":"'"$work"'"}'
    local lv
    for lv in low medium high xhigh max; do
        plain="$(render "{$base,\"effort\":{\"level\":\"$lv\"}}" | strip)"
        [[ "$plain" == "Opus 5.5 (1M) $lv │ "* ]] || { good=false; echo "    $lv: $plain"; }
    done
    plain="$(render "{$base}" | strip)"
    [[ "$plain" == "Opus 5.5 (1M) │ "* ]] || { good=false; echo "    no effort: $plain"; }
    # an escape sequence inside the value is dropped, not passed to the terminal
    out="$(render "{$base,\"effort\":{\"level\":\"hi\\u001b]0;owned\\u0007gh\"}}")"
    [[ "$out" != *$'\033]0;'* && "$(strip <<< "$out")" == *"(1M) hi0ownedgh │"* ]] || { good=false; echo "    escape in the value: $(cat -v <<< "$out")"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_claude_statusline_cache_hint() {
    local desc="statusline-command.sh: suggests /compact while the cache is warm and the context is large (\"now\" under 5 min left), /clear? once cold and large, nothing otherwise"
    local script="$SCRIPTS_DIR/../claude/statusline-command.sh" good=true work now
    work="$(mktemp -d)"
    now="$(date +%s)"
    render() { HOME="$work" XDG_CACHE_HOME="$work/cache" bash "$script" <<< "$1" | tail -1 | sed $'s/\033\\[[0-9;]*m//g'; }
    # input JSON with the given prompt_cache object and total_input_tokens value
    json() {
        printf '{"model":{"display_name":"M"},"workspace":{"current_dir":"%s"},"context_window":{"total_input_tokens":%s}%s}' \
            "$work" "$2" "${1:+,\"prompt_cache\":$1}"
    }
    # expect DESC PROMPT_CACHE TOKENS WANT: WANT is the hint expected on line 2, "" for none
    expect() {
        local plain; plain="$(render "$(json "$2" "$3")")"
        if [[ -z "$4" ]]; then
            [[ "$plain" != *"→"* ]] || { good=false; echo "    $1: unexpected hint: $plain"; }
        else
            [[ "$plain" == *" $4" || "$plain" == *" $4 │"* ]] || { good=false; echo "    $1: want '$4': $plain"; }
        fi
    }
    local warm30='{"warm":true,"expires_at":'$((now + 1800))'}'
    local warm2='{"warm":true,"expires_at":'$((now + 120))'}'
    local cold='{"warm":false,"expires_at":null}'
    expect "warm, small context"         "$warm30" 100000 ""
    expect "warm, just under threshold"  "$warm30" 149999 ""
    expect "warm, at threshold"          "$warm30" 150000 "→/compact"
    expect "warm, large context"         "$warm30" 400000 "→/compact"
    expect "warm, expiring, large"       "$warm2"  400000 "→/compact now"
    expect "warm, expiring, small"       "$warm2"  100000 ""
    expect "warm, no expires_at"         '{"warm":true}' 400000 "→/compact"
    expect "cold, small context"         "$cold" 49999 ""
    expect "cold, at threshold"          "$cold" 50000 "→/clear?"
    expect "cold, large context"         "$cold" 400000 "→/clear?"
    expect "no prompt_cache yet"         ""      400000 ""
    expect "tokens not a number"         "$warm30" '"lots"' ""
    expect "tokens null (after compact)" "$cold" null ""
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_claude_repo_files_publishable() {
    local desc="claude/ files exist, are not gitignored, contain no obvious secrets, and the fragment holds only statusLine"
    local root="$SCRIPTS_DIR/.." good=true f
    for f in CLAUDE.md statusline-command.sh statusline.json scripts/usage_report.py skills/usage-tuning/SKILL.md \
        scripts/hagent.py scripts/pyrun skills/herdr-agents/SKILL.md systemd/hagent-clean.service systemd/hagent-clean.timer \
        hooks/git_guard.py hooks/lint_on_edit.py; do
        [[ -s "$root/claude/$f" ]] || { good=false; echo "    missing claude/$f"; continue; }
        if git -C "$root" rev-parse --git-dir >/dev/null 2>&1 && git -C "$root" check-ignore -q "claude/$f"; then good=false; echo "    claude/$f is gitignored"; fi
        ! grep -qE 'sk-ant-|ghp_[A-Za-z0-9]|AKIA[0-9A-Z]{12}|xox[bp]-|BEGIN [A-Z ]*PRIVATE KEY' "$root/claude/$f" || { good=false; echo "    secret-like string in claude/$f"; }
    done
    [[ "$(jq -c 'keys' "$root/claude/statusline.json" 2>/dev/null)" == '["statusLine"]' ]] || { good=false; echo "    statusline.json has keys other than statusLine"; }
    [[ -x "$root/claude/statusline-command.sh" ]] || { good=false; echo "    statusline-command.sh not executable"; }
    [[ -x "$root/claude/scripts/hagent.py" ]] || { good=false; echo "    hagent.py not executable"; }
    # loaded into every session, so its length is a standing cost
    (( $(wc -l < "$root/claude/CLAUDE.md") <= 100 )) || { good=false; echo "    claude/CLAUDE.md is over 100 lines"; }
    # the project's own CLAUDE.md must be committable too
    if git -C "$root" rev-parse --git-dir >/dev/null 2>&1; then
        [[ -s "$root/CLAUDE.md" ]] && ! git -C "$root" check-ignore -q CLAUDE.md || { good=false; echo "    project CLAUDE.md missing or gitignored"; }
    fi
    [[ -x "$root/claude/hooks/git_guard.py" && -x "$root/claude/hooks/lint_on_edit.py" && -x "$root/claude/scripts/pyrun" ]] || { good=false; echo "    a hook or pyrun is not executable"; }
    ! grep -qE '/mnt/c/Users/[A-Za-z0-9_.-]+/|/home/[a-z][a-z0-9_-]+/' "$root/claude/scripts/hagent.py" "$root/claude/skills/herdr-agents/SKILL.md" \
        "$root/claude/hooks/git_guard.py" "$root/claude/hooks/lint_on_edit.py" || { good=false; echo "    personal-looking absolute path in hagent or hook files"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_claude_usage_report_runs_without_config() {
    local desc="claude/scripts/usage_report.py needs no personal paths: with no config and an empty HOME it exits 0 and scans only the local ~/.claude"
    local root="$SCRIPTS_DIR/.." work out good=true
    work="$(mktemp -d)"; mkdir -p "$work/.claude/projects"
    if ! "$root/claude/scripts/pyrun" -c '' >/dev/null 2>&1; then ok "$desc (skipped: no Python 3.14+)"; rm -rf "$work"; return; fi
    out="$(HOME="$work" "$root/claude/scripts/pyrun" -I "$root/claude/scripts/usage_report.py" --days 1 2>&1)" || { good=false; echo "    script failed: $out"; }
    grep -q -- '- LOCAL: ' <<<"$out" || { good=false; echo "    expected a single LOCAL source"; }
    ! grep -rqE '/mnt/c/Users/[A-Za-z0-9_.-]+/|/home/[a-z][a-z0-9_-]+/' "$root/claude/scripts/usage_report.py" "$root/claude/skills/usage-tuning/SKILL.md" \
        || { good=false; echo "    personal-looking absolute path in usage-tuning files"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_portfolio_listing() {
    local desc="published to the portfolio site: .github/portfolio.yml is opted in, and README already has the badge block the site looks for (so its sync never commits to this repo)"
    local root="$SCRIPTS_DIR/.." good=true f want got
    f="$root/.github/portfolio.yml"
    grep -qE '^enabled:[[:space:]]*true[[:space:]]*$' "$f" 2>/dev/null || { good=false; echo "    portfolio.yml missing or not enabled"; }
    grep -qE '^description:[[:space:]]*"[^"]+"' "$f" 2>/dev/null || { good=false; echo "    portfolio.yml has no description"; }
    want='<!-- portfolio-badge -->
[![Portfolio Docs](https://img.shields.io/badge/docs-yusukensanta.github.io-blue?style=flat-square)](https://yusukensanta.github.io/projects/dot_files/)
<!-- portfolio-badge -->'
    got="$(sed -n '/<!-- portfolio-badge -->/,+2p' "$root/README.md")"
    [[ "$got" == "$want" ]] || { good=false; echo "    README badge block differs: $got"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}


# --- ~/.zshenv managed block ---

test_managed_block_merge() {
    local desc="merge_managed_block: creates, appends without touching other lines, replaces in place, idempotent, refuses a broken marker, honours dry-run, backs up"
    local work; work="$(mktemp -d)"
    local lib="$SCRIPTS_DIR/lib/sync_common.sh" good=true
    local src="$work/src" dest="$work/home/.zshenv"
    mkdir -p "$work/home"
    # m [PREFIX_CMD]: run merge_managed_block src -> dest in a clean bash,
    # optionally after PREFIX_CMD (e.g. "DRY_RUN=true;"); prints its output.
    m() { local pre="${1:-}"; HOME="$work/home" bash -c "source \"\$1\"; $pre merge_managed_block \"\$2\" \"\$3\"" _ "$lib" "$src" "$dest" 2>&1; }

    # 1. Missing dest: created, markers present.
    printf 'A=1\n' > "$src"
    m >/dev/null
    grep -qxF 'A=1' "$dest" && grep -q '^# >>> dot_files managed block' "$dest" && grep -q '^# <<< dot_files managed block' "$dest" || { good=false; echo "    not created"; }

    # 2. Existing foreign content (rustup-style) is preserved on append.
    printf '. "$HOME/.cargo/env"\nexport FOO=bar' > "$dest"      # note: no trailing newline
    m >/dev/null
    grep -qxF '. "$HOME/.cargo/env"' "$dest" && grep -qxF 'export FOO=bar' "$dest" && grep -qxF 'A=1' "$dest" || { good=false; echo "    foreign lines lost on append"; }

    # 3. Idempotent.
    local before; before="$(cksum < "$dest")"
    local out; out="$(m)"
    [[ "$out" == *"already up to date"* && "$(cksum < "$dest")" == "$before" ]] || { good=false; echo "    not idempotent: $out"; }

    # 4. Changed source replaces the block IN PLACE; lines after it stay after it.
    printf 'export AFTER=1\n' >> "$dest"
    printf 'A=2\nB=3\n' > "$src"
    m >/dev/null
    grep -qxF 'A=2' "$dest" && grep -qxF 'B=3' "$dest" && ! grep -qxF 'A=1' "$dest" || { good=false; echo "    block not replaced"; }
    [[ "$(grep -c '>>> dot_files managed block' "$dest")" == "1" ]] || { good=false; echo "    block duplicated"; }
    [[ "$(tail -1 "$dest")" == "export AFTER=1" ]] || { good=false; echo "    block moved / trailing line lost"; }
    grep -qxF '. "$HOME/.cargo/env"' "$dest" || { good=false; echo "    foreign line lost on replace"; }

    # 5. Begin marker without end marker: refused, file untouched.
    printf 'X=1\n# >>> dot_files managed block (edits between these markers are overwritten) >>>\nY=2\nZ=3\n' > "$dest"
    before="$(cksum < "$dest")"
    if m >/dev/null; then good=false; echo "    broken marker not refused"; fi
    [[ "$(cksum < "$dest")" == "$before" ]] || { good=false; echo "    broken-marker file was modified"; }

    # 6. Dry-run writes nothing; real run leaves a backup of the old file.
    printf 'KEEP=1\n' > "$dest"; before="$(cksum < "$dest")"
    m "DRY_RUN=true;" >/dev/null
    [[ "$(cksum < "$dest")" == "$before" ]] || { good=false; echo "    dry-run modified the file"; }
    # Each m is a new shell, so each run's BACKUP_ROOT is stamped to the
    # second: once the steps above cross a second, their backups sit in other
    # directories, and the find below could pick one of those. Start clean.
    rm -rf "$work/home/.dotfiles-sync-backup"
    m >/dev/null
    local bk; bk="$(find "$work/home/.dotfiles-sync-backup" -path '*managed_block*' -name .zshenv 2>/dev/null | head -1)"
    [[ -n "$bk" && "$(<"$bk")" == "KEEP=1" ]] || { good=false; echo "    backup missing/wrong"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_zshenv_block_content() {
    local desc="repo .zshenv block sets skip_global_compinit=1, stamps the start time only for interactive shells, parses cleanly, and sync_to_host merges it"
    local f="$SCRIPTS_DIR/../.zshenv" good=true
    [[ -f "$f" ]] || { fail "$desc (missing)"; return; }
    grep -qxF 'skip_global_compinit=1' "$f" || { good=false; echo "    skip_global_compinit=1 missing"; }
    grep -q '\[\[ -o interactive \]\]' "$f" && grep -q '_dotfiles_t0=\$EPOCHREALTIME' "$f" || { good=false; echo "    interactive-only timestamp missing"; }
    if command -v zsh >/dev/null 2>&1; then
        zsh -n "$f" || { good=false; echo "    zsh -n failed"; }
        # Non-interactive shells must not pay for / be changed by the stamp.
        [[ "$(zsh -fc "source '$f'; print -r -- \${+_dotfiles_t0}")" == "0" ]] || { good=false; echo "    stamp set in a non-interactive shell"; }
    fi
    grep -q 'merge_managed_block "\$REPO_DIR/.zshenv" "\$HOME/.zshenv"' "$SCRIPTS_DIR/sync_to_host.sh" || { good=false; echo "    sync_to_host.sh does not merge it"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

# --- machine-local settings (work / personal) ---

test_local_settings_lib() {
    local desc="local_settings.sh: loads the untracked file (default path or DOTFILES_INSTALL_LOCAL); a variable set in the environment wins even when empty; no file is fine; check_names rejects an unknown name"
    local lib="$SCRIPTS_DIR/lib/local_settings.sh" good=true work got
    work="$(mktemp -d)"; mkdir -p "$work/cfg/dot_files"
    printf 'A_SKIP="x y"\nB_SKIP="z"\n' > "$work/cfg/dot_files/install.local.sh"
    got="$(unset A_SKIP B_SKIP; XDG_CONFIG_HOME="$work/cfg"; source "$lib"; load_local_settings A_SKIP B_SKIP >/dev/null; echo "$A_SKIP|$B_SKIP")"
    [[ "$got" == "x y|z" ]] || { good=false; echo "    file not loaded: $got"; }
    got="$(unset B_SKIP; A_SKIP=""; XDG_CONFIG_HOME="$work/cfg"; source "$lib"; load_local_settings A_SKIP B_SKIP >/dev/null; echo "$A_SKIP|$B_SKIP")"
    [[ "$got" == "|z" ]] || { good=false; echo "    empty env value should win: $got"; }
    got="$(unset A_SKIP; export DOTFILES_INSTALL_LOCAL="$work/cfg/dot_files/install.local.sh" XDG_CONFIG_HOME="$work/none"; source "$lib"; load_local_settings A_SKIP >/dev/null; echo "$A_SKIP")"
    [[ "$got" == "x y" ]] || { good=false; echo "    DOTFILES_INSTALL_LOCAL not used: $got"; }
    got="$(unset A_SKIP DOTFILES_INSTALL_LOCAL; export XDG_CONFIG_HOME="$work/none"; source "$lib"; load_local_settings A_SKIP && echo "ok:${A_SKIP:-unset}")"
    [[ "$got" == "ok:unset" ]] || { good=false; echo "    missing file: $got"; }
    (source "$lib"; check_names X_SKIP "b a" "a b c") || { good=false; echo "    known names rejected"; }
    if got="$(source "$lib"; check_names X_SKIP "a dockr" "a b c" 2>&1)"; then good=false; echo "    unknown name accepted"; fi
    [[ "$got" == *"Unknown name in X_SKIP: dockr"* ]] || { good=false; echo "    message: $got"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_libraries_steps() {
    local desc="install_libraries.sh: LIBRARIES_SKIP leaves steps out (env or install.local.sh); an unknown step name installs nothing; a failed step stops at its failing command, later steps still run, exit 1; LIBRARIES_MISE_RUNTIMES picks the runtimes"
    local script="$SCRIPTS_DIR/install_libraries.sh" out good=true
    local stubs="sudo apt-get apt-add-repository apt-cache curl unzip git mise cargo pip nvim gpg dpkg lsb_release uname"
    # everything: docker's apt repo is set up, runtimes are the default list
    out="$(run_install_script_stubbed "$script" "$stubs" ONLY_STUBS=1)"
    [[ "$out" == *"sudo apt-get install -y docker-ce"* \
        && "$out" == *"mise use --global go@latest"* && "$out" == *"mise use --global poetry@latest"* && "$out" == *"exit=0"* ]] || { good=false; echo "    full run: $out"; }
    # dev tools: Go yq from mise (never apt's Python yq), btop from apt, hyperfine/tokei from cargo
    [[ "$out" == *"mise use --global yq@latest"* && "$out" == *"sudo apt-get install -y btop"* && "$out" == *"cargo install --locked hyperfine"* && "$out" == *"cargo install --locked tokei"* ]] || { good=false; echo "    dev tools: $out"; }
    ! grep -qE '^sudo apt-get install .*\byq\b' <<< "$out" || { good=false; echo "    yq must not come from apt"; }
    # the lint_on_edit hook's linters: shellcheck from apt, actionlint from mise
    grep -qE '^sudo apt-get install .*\bshellcheck\b' <<< "$out" && [[ "$out" == *"mise use --global actionlint@latest"* ]] \
        || { good=false; echo "    linters: $out"; }
    # with rust: coursier for Metals, pins from rust-toolchain.toml, the toolchain's rust-analyzer
    [[ "$out" == *"mise use --global coursier@latest"* && "$out" == *"mise settings add idiomatic_version_file_enable_tools rust"* \
        && "$out" == *"mise exec -- rustup component add rust-analyzer rust-src"* ]] || { good=false; echo "    rust/scala tooling: $out"; }
    # skipped from the environment
    out="$(run_install_script_stubbed "$script" "$stubs" ONLY_STUBS=1 LIBRARIES_SKIP="docker mise")"
    [[ "$out" != *"docker"* && "$out" != *"mise use"* && "$out" == *"pip install pynvim"* && "$out" == *"exit=0"* ]] || { good=false; echo "    env skip: $out"; }
    # skipped from the machine-local file, with a shorter runtime list
    local cfg; cfg="$(mktemp -d)"; mkdir -p "$cfg/dot_files"
    printf 'LIBRARIES_SKIP="docker"\nLIBRARIES_MISE_RUNTIMES="node python"\n' > "$cfg/dot_files/install.local.sh"
    out="$(run_install_script_stubbed "$script" "$stubs" ONLY_STUBS=1 XDG_CONFIG_HOME="$cfg")"
    [[ "$out" != *"docker"* && "$out" == *"mise use --global node@latest"* && "$out" == *"mise use --global python@latest"* \
        && "$out" != *"go@latest"* && "$out" != *"rustup"* && "$out" != *"mise settings"* && "$out" == *"exit=0"* ]] || { good=false; echo "    file skip/runtimes: $out"; }
    # the environment wins over the file; an empty runtime list installs none
    out="$(run_install_script_stubbed "$script" "$stubs" ONLY_STUBS=1 XDG_CONFIG_HOME="$cfg" LIBRARIES_SKIP= LIBRARIES_MISE_RUNTIMES=)"
    [[ "$out" == *"docker-ce"* && "$out" != *"mise use"* ]] || { good=false; echo "    env over file: $out"; }
    rm -rf "$cfg"
    # a misspelt step name stops the run before anything is installed
    out="$(run_install_script_stubbed "$script" "$stubs" ONLY_STUBS=1 LIBRARIES_SKIP="dockr")"
    [[ "$out" == "exit=1" ]] || { good=false; echo "    unknown name: $out"; }
    # sudo denied: the packages step stops at its first command (no
    # `apt-get install` after the failed update), the later steps still run
    out="$(run_install_script_stubbed "$script" "$stubs" ONLY_STUBS=1 FAKE_SUDO_DENIED=1)"
    [[ "$out" == "sudo apt-get update"$'\n'* && "$out" != *"sudo apt-get install -y"*"curl"* \
        && "$out" == *"mise use --global go@latest"* && "$out" == *"pip install pynvim"* && "$out" == *"exit=1"* ]] || { good=false; echo "    failed step: $out"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_zsh_tools_installs_delta() {
    local desc="install_zsh_tools.sh: installs delta (git's pager) via brew or apt, falls back to cargo when apt has none, skippable, and a missing delta is a warning, not a failure"
    local script="$SCRIPTS_DIR/install_zsh_tools.sh" out good=true
    out="$(run_install_script_stubbed "$script" "brew curl cargo zsh starship sheldon" ONLY_STUBS=1 FAKE_OS=Darwin)"
    [[ "$out" == *"brew install git-delta"* && "$out" == *"exit=0"* ]] || { good=false; echo "    brew: $out"; }
    # apt (the stubbed apt-get installs nothing), so cargo builds it
    out="$(run_install_script_stubbed "$script" "sudo apt-get curl cargo zsh starship sheldon" ONLY_STUBS=1)"
    [[ "$out" == *"sudo apt-get install -y git-delta"*"cargo install --locked git-delta"* && "$out" == *"exit=0"* ]] || { good=false; echo "    apt + cargo: $out"; }
    out="$(run_install_script_stubbed "$script" "sudo apt-get curl zsh starship sheldon" ONLY_STUBS=1)"
    [[ "$out" == *"exit=0"* ]] || { good=false; echo "    no delta and no cargo must not fail: $out"; }
    out="$(run_install_script_stubbed "$script" "sudo apt-get curl cargo zsh starship sheldon" ONLY_STUBS=1 ZSH_TOOLS_SKIP=delta)"
    [[ "$out" != *"git-delta"* ]] || { good=false; echo "    skipped: $out"; }
    out="$(run_install_script_stubbed "$script" "sudo apt-get curl cargo zsh starship sheldon delta" ONLY_STUBS=1)"
    [[ "$out" != *"git-delta"* ]] || { good=false; echo "    already installed: $out"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_zsh_tools_installs_gitleaks() {
    local desc="install_zsh_tools.sh: installs gitleaks (the git hooks' scanner) with brew, upgrades one older than its minimum, leaves a current one alone, skippable"
    local script="$SCRIPTS_DIR/install_zsh_tools.sh" out good=true
    out="$(run_install_script_stubbed "$script" "brew curl cargo zsh starship sheldon delta" ONLY_STUBS=1 FAKE_OS=Darwin)"
    [[ "$out" == *"brew install gitleaks"* && "$out" == *"exit=0"* ]] || { good=false; echo "    brew: $out"; }
    out="$(run_install_script_stubbed "$script" "brew curl cargo zsh starship sheldon delta gitleaks" ONLY_STUBS=1 FAKE_OS=Darwin)"
    [[ "$out" != *"gitleaks"* ]] || { good=false; echo "    already current: $out"; }
    out="$(run_install_script_stubbed "$script" "brew curl cargo zsh starship sheldon delta gitleaks" ONLY_STUBS=1 FAKE_OS=Darwin FAKE_GITLEAKS_VERSION=8.18.2 FAKE_UPGRADE_FIXES=gitleaks)"
    [[ "$out" == *"brew upgrade gitleaks"* && "$out" == *"exit=0"* ]] || { good=false; echo "    too old: $out"; }
    out="$(run_install_script_stubbed "$script" "brew curl cargo zsh starship sheldon delta" ONLY_STUBS=1 FAKE_OS=Darwin ZSH_TOOLS_SKIP=gitleaks)"
    [[ "$out" != *"gitleaks"* ]] || { good=false; echo "    skipped: $out"; }
    # apt machine without gitleaks: not from apt (too old there), a failed
    # release download is a warning, not a failure
    out="$(run_install_script_stubbed "$script" "sudo apt-get curl cargo zsh starship sheldon delta" ONLY_STUBS=1)"
    [[ "$out" != *"apt-get install -y gitleaks"* && "$out" == *"exit=0"* ]] || { good=false; echo "    apt: $out"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_gitleaks_release_verifies_checksum() {
    local desc="install_zsh_tools.sh: without brew, gitleaks comes from a pinned release for this OS/arch and is installed only when its sha256 matches"
    local script="$SCRIPTS_DIR/install_zsh_tools.sh" good=true fixture out want
    fixture="$(mktemp -d)"
    mkdir -p "$fixture/src"
    printf '#!/bin/sh\necho gitleaks version 8.30.1\n' > "$fixture/src/gitleaks"
    tar -czf "$fixture/payload" -C "$fixture/src" gitleaks
    want="$(sha256_of "$fixture/payload")"
    # $1=expected checksum, $2=uname -s, $3=uname -m; prints the output, the
    # URL fetched, then the exit status
    run_release() (
        export HOME="$fixture/home"
        # shellcheck source=/dev/null
        source "$script"
        set +e
        local sum="$1" fake_os="$2" fake_machine="$3"
        gitleaks_sha256_for() { echo "$sum"; }
        uname() { case "$1" in -m) echo "$fake_machine" ;; *) echo "$fake_os" ;; esac; }
        curl() {
            local a prev=""
            for a in "$@"; do
                [[ "$prev" == -o ]] && cp "$fixture/payload" "$a"
                [[ "$a" == https://* ]] && echo "url=$a"
                prev="$a"
            done
        }
        install_gitleaks_release 2>&1
        echo "exit=$?"
    )
    local exe="$fixture/home/.local/bin/gitleaks"
    out="$(run_release 0000 Linux x86_64)"
    [[ "$out" == *"checksum"*"exit=1"* && ! -e "$exe" ]] || { good=false; echo "    mismatch must not install: $out"; }
    out="$(run_release "$want" Linux x86_64)"
    [[ "$out" == *"/v8.30.1/gitleaks_8.30.1_linux_x64.tar.gz"*"exit=0" && -x "$exe" ]] || { good=false; echo "    match should install: $out"; }
    out="$(run_release "$want" Darwin arm64)"
    [[ "$out" == *"_darwin_arm64.tar.gz"*"exit=0" ]] || { good=false; echo "    darwin arm64: $out"; }
    out="$(run_release "$want" Linux riscv64)"
    [[ "$out" != *url=* && "$out" == *"exit=1" ]] || { good=false; echo "    unknown arch must not download: $out"; }
    local p
    for p in linux_x64 linux_arm64 darwin_x64 darwin_arm64; do
        [[ "$(source "$script"; gitleaks_sha256_for "$p")" =~ ^[0-9a-f]{64}$ ]] || { good=false; echo "    no pinned sha256 for $p"; }
    done
    rm -rf "$fixture"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

# run_release_installer SCRIPT FN MEMBER SUM OS MACHINE: sources SCRIPT in a
# throwaway HOME, makes uname report OS/MACHINE and curl "download" a tarball
# holding MEMBER (a script printing "fake"), then runs FN. SUM is the sha256
# FN is told to expect: "pinned" keeps pins.sh's real one (which the fake
# tarball never matches), "fixture" the fake tarball's own. Prints the URLs
# fetched, FN's output and "exit=N", then "installed=<second line>" for
# each file that landed in ~/.local/bin.
run_release_installer() (
    # fake_*: not os/machine, which release_platform's own locals would shadow
    # inside the uname stub (bash scoping is dynamic)
    local script="$1" fn="$2" member="$3" sum="$4" fake_os="$5" fake_machine="$6" box
    box="$(mktemp -d)"
    mkdir -p "$box/src/$(dirname "$member")" "$box/home"
    printf '#!/bin/sh\necho fake\n' > "$box/src/$member"
    tar -czf "$box/payload" -C "$box/src" "$member"
    export HOME="$box/home"
    # shellcheck source=/dev/null
    source "$script"
    set +e
    local fixture_sum; fixture_sum="$(sha256_of "$box/payload")"
    uname() { case "$1" in -m) echo "$fake_machine" ;; *) echo "$fake_os" ;; esac; }
    curl() {
        local a prev=""
        for a in "$@"; do
            [[ "$prev" == -o ]] && cp "$box/payload" "$a"
            [[ "$a" == https://* ]] && echo "url=$a"
            prev="$a"
        done
    }
    if [[ "$sum" == fixture ]]; then
        # every <tool>_sha256_for answers with the fake tarball's checksum
        gitleaks_sha256_for() { echo "$fixture_sum"; }
        starship_sha256_for() { echo "$fixture_sum"; }
        sheldon_sha256_for() { [[ "$1" == darwin_x64 ]] || echo "$fixture_sum"; }
        fzf_sha256_for() { echo "$fixture_sum"; }
        mise_sha256_for() { echo "$fixture_sum"; }
    fi
    "$fn" 2>&1
    echo "exit=$?"
    local f
    for f in "$box/home/.local/bin/"*; do [[ -f "$f" ]] && echo "installed=$(sed -n 2p "$f")"; done
    rm -rf "$box"
)

test_release_installers_pinned_and_checked() {
    local desc="starship, sheldon, fzf (install_zsh_tools.sh) and mise (install_libraries.sh) come from pinned release assets for each OS/arch (musl on Linux), installed into ~/.local/bin only when the sha256 matches; no curl|sh left"
    local zt="$SCRIPTS_DIR/install_zsh_tools.sh" il="$SCRIPTS_DIR/install_libraries.sh" good=true out c
    local STARSHIP_VERSION SHELDON_VERSION FZF_VERSION MISE_VERSION
    # shellcheck source=../lib/pins.sh
    source "$SCRIPTS_DIR/lib/pins.sh"
    local gh=https://github.com
    # script fn member uname-s uname-m expected-url
    local cases=(
        "$zt install_starship_release starship Linux x86_64 $gh/starship/starship/releases/download/v$STARSHIP_VERSION/starship-x86_64-unknown-linux-musl.tar.gz"
        "$zt install_starship_release starship Linux aarch64 $gh/starship/starship/releases/download/v$STARSHIP_VERSION/starship-aarch64-unknown-linux-musl.tar.gz"
        "$zt install_starship_release starship Darwin x86_64 $gh/starship/starship/releases/download/v$STARSHIP_VERSION/starship-x86_64-apple-darwin.tar.gz"
        "$zt install_starship_release starship Darwin arm64 $gh/starship/starship/releases/download/v$STARSHIP_VERSION/starship-aarch64-apple-darwin.tar.gz"
        "$zt install_sheldon_release sheldon Linux x86_64 $gh/rossmacarthur/sheldon/releases/download/$SHELDON_VERSION/sheldon-$SHELDON_VERSION-x86_64-unknown-linux-musl.tar.gz"
        "$zt install_sheldon_release sheldon Linux aarch64 $gh/rossmacarthur/sheldon/releases/download/$SHELDON_VERSION/sheldon-$SHELDON_VERSION-aarch64-unknown-linux-musl.tar.gz"
        "$zt install_sheldon_release sheldon Darwin arm64 $gh/rossmacarthur/sheldon/releases/download/$SHELDON_VERSION/sheldon-$SHELDON_VERSION-aarch64-apple-darwin.tar.gz"
        "$zt install_fzf_release fzf Linux x86_64 $gh/junegunn/fzf/releases/download/v$FZF_VERSION/fzf-$FZF_VERSION-linux_amd64.tar.gz"
        "$zt install_fzf_release fzf Linux aarch64 $gh/junegunn/fzf/releases/download/v$FZF_VERSION/fzf-$FZF_VERSION-linux_arm64.tar.gz"
        "$zt install_fzf_release fzf Darwin x86_64 $gh/junegunn/fzf/releases/download/v$FZF_VERSION/fzf-$FZF_VERSION-darwin_amd64.tar.gz"
        "$zt install_fzf_release fzf Darwin arm64 $gh/junegunn/fzf/releases/download/v$FZF_VERSION/fzf-$FZF_VERSION-darwin_arm64.tar.gz"
        "$il install_mise_release mise/bin/mise Linux x86_64 $gh/jdx/mise/releases/download/v$MISE_VERSION/mise-v$MISE_VERSION-linux-x64-musl.tar.gz"
        "$il install_mise_release mise/bin/mise Linux aarch64 $gh/jdx/mise/releases/download/v$MISE_VERSION/mise-v$MISE_VERSION-linux-arm64-musl.tar.gz"
        "$il install_mise_release mise/bin/mise Darwin x86_64 $gh/jdx/mise/releases/download/v$MISE_VERSION/mise-v$MISE_VERSION-macos-x64.tar.gz"
        "$il install_mise_release mise/bin/mise Darwin arm64 $gh/jdx/mise/releases/download/v$MISE_VERSION/mise-v$MISE_VERSION-macos-arm64.tar.gz"
    )
    local script fn member os machine url
    for c in "${cases[@]}"; do
        read -r script fn member os machine url <<< "$c"
        # the right asset, installed when its checksum matches
        out="$(run_release_installer "$script" "$fn" "$member" fixture "$os" "$machine")"
        [[ "$out" == "url=$url"$'\n'"exit=0"$'\n'"installed=echo fake" ]] || { good=false; echo "    $fn $os/$machine: $out"; }
        # pins.sh's real checksum never matches the fake asset: refused, nothing installed
        out="$(run_release_installer "$script" "$fn" "$member" pinned "$os" "$machine")"
        [[ "$out" == *"checksum mismatch"*"exit=1" && "$out" != *installed=* ]] || { good=false; echo "    $fn $os/$machine with a wrong checksum: $out"; }
    done
    # no asset for the platform: nothing downloaded
    out="$(run_release_installer "$zt" install_sheldon_release sheldon fixture Darwin x86_64)"
    [[ "$out" != *url=* && "$out" == *"exit=1" ]] || { good=false; echo "    sheldon has no Intel macOS asset: $out"; }
    out="$(run_release_installer "$zt" install_starship_release starship fixture Linux riscv64)"
    [[ "$out" != *url=* && "$out" == *"exit=1" ]] || { good=false; echo "    unknown arch: $out"; }
    # nothing pipes a downloaded script into a shell any more (Homebrew's own
    # installer, run as upstream documents, is the accepted exception)
    ! grep -nE 'curl[^#]*\|[[:space:]]*(sudo[[:space:]]+)?(ba|z)?sh\b' "$zt" "$il" || { good=false; echo "    curl | sh is back"; }
    ! grep -nE '^[^#]*(mise\.run|starship\.rs/install|crate\.sh|junegunn/fzf\.git)' "$zt" "$il" || { good=false; echo "    an unpinned installer is back"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_pins_file_format() {
    local desc="pins.sh: one VERSION per tool with its '# github:' source, a 40-hex TPM_COMMIT, a sha256 for every platform with an upstream asset, and versions no older than min_versions.sh"
    local pins="$SCRIPTS_DIR/lib/pins.sh" good=true name p sum
    for name in GITLEAKS STARSHIP SHELDON FZF MISE; do
        grep -qE "^${name}_VERSION=[0-9]+(\.[0-9]+)+  # github: [A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$" "$pins" || { good=false; echo "    ${name}_VERSION line"; }
    done
    grep -qE '^TPM_COMMIT=[0-9a-f]{40}  # github: tmux-plugins/tpm$' "$pins" || { good=false; echo "    TPM_COMMIT line"; }
    for name in gitleaks starship sheldon fzf mise; do
        for p in linux_x64 linux_arm64 darwin_x64 darwin_arm64; do
            [[ "$name/$p" == sheldon/darwin_x64 ]] && continue
            sum="$(source "$pins"; "${name}_sha256_for" "$p")"
            [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || { good=false; echo "    no sha256 for $name $p"; }
        done
    done
    [[ -z "$(source "$pins"; sheldon_sha256_for darwin_x64)" ]] || { good=false; echo "    sheldon has no darwin_x64 asset, so no checksum"; }
    local got
    got="$(source "$pins"; source "$SCRIPTS_DIR/lib/min_versions.sh"
        version_ge "$FZF_VERSION" "$(min_version_for fzf)" || echo fzf
        version_ge "$SHELDON_VERSION" "$(min_version_for sheldon)" || echo sheldon
        version_ge "$GITLEAKS_VERSION" "$(min_version_for gitleaks)" || echo gitleaks)"
    [[ -z "$got" ]] || { good=false; echo "    pinned below the minimum: $got"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_cargo_installs_locked_and_pinned() {
    local desc="cargo installs use --locked; sheldon's is the pinned version"
    local out good=true version
    version="$(source "$SCRIPTS_DIR/lib/pins.sh"; echo "$SHELDON_VERSION")"
    out="$(run_install_script_stubbed "$SCRIPTS_DIR/install_zsh_tools.sh" "sudo apt-get curl cargo zsh starship" ONLY_STUBS=1)"
    [[ "$out" == *$'\n'"cargo install --locked sheldon@$version"$'\n'* && "$out" == *"cargo install --locked git-delta"* ]] || { good=false; echo "    zsh tools: $out"; }
    out="$(run_install_script_stubbed "$SCRIPTS_DIR/install_libraries.sh" "sudo apt-get curl cargo mise pip nvim git gpg dpkg lsb_release apt-cache" ONLY_STUBS=1 LIBRARIES_SKIP="packages macos fonts mise tpm docker neovim")"
    [[ "$(grep -c '^cargo install --locked ' <<< "$out")" == 7 && "$(grep -c '^cargo install' <<< "$out")" == 7 ]] || { good=false; echo "    libraries: $out"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_tpm_pinned_commit() {
    local desc="install_libraries.sh: tpm is cloned and checked out at pins.sh's TPM_COMMIT; a failed checkout leaves no tpm behind; an existing tpm is left alone"
    local out good=true commit
    commit="$(source "$SCRIPTS_DIR/lib/pins.sh"; echo "$TPM_COMMIT")"
    local skip="packages macos fonts mise docker cargo neovim"
    out="$(run_install_script_stubbed "$SCRIPTS_DIR/install_libraries.sh" "git" ONLY_STUBS=1 LIBRARIES_SKIP="$skip")"
    [[ "$out" == *"git clone --quiet https://github.com/tmux-plugins/tpm TMP/home/.tmux/plugins/tpm"$'\n'"git -C TMP/home/.tmux/plugins/tpm "*"checkout --quiet $commit"$'\n'* && "$out" == *"exit=0" ]] || { good=false; echo "    pinned: $out"; }
    out="$(run_install_script_stubbed "$SCRIPTS_DIR/install_libraries.sh" "git" ONLY_STUBS=1 LIBRARIES_SKIP="$skip" FAKE_GIT_CHECKOUT_FAILS=1)"
    [[ "$out" == *"checkout --quiet $commit"*"exit=1" ]] || { good=false; echo "    failed checkout: $out"; }
    # the clone made the directory; the failed checkout must remove it
    local box; box="$(mktemp -d)"
    ( export HOME="$box"
      # shellcheck source=/dev/null
      source "$SCRIPTS_DIR/install_libraries.sh"; set +e
      git() { if [[ "$1" == clone ]]; then mkdir -p "${*: -1}"; else return 1; fi; }
      install_tpm 2>/dev/null )
    [[ ! -e "$box/.tmux/plugins/tpm" ]] || { good=false; echo "    a tpm at the wrong commit was left behind"; }
    mkdir -p "$box/.tmux/plugins/tpm" "$box/.tmux/plugins/tmux-continuum"
    out="$(export HOME="$box"
        # shellcheck source=/dev/null
        source "$SCRIPTS_DIR/install_libraries.sh"; set +e; git() { echo "git $*"; }; install_tpm)"
    [[ -z "$out" ]] || { good=false; echo "    existing tpm touched: $out"; }
    rm -rf "$box"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_continuum_pinned_commit() {
    local desc="install_libraries.sh: the tpm step clones tmux-continuum at pins.sh's CONTINUUM_COMMIT (so TPM skips it); a failed checkout leaves no folder behind; an existing one is left alone; .tmux.conf keeps its @plugin line without #ref"
    local out good=true commit
    commit="$(source "$SCRIPTS_DIR/lib/pins.sh"; echo "$CONTINUUM_COMMIT")"
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { good=false; echo "    CONTINUUM_COMMIT is not a 40-hex sha: $commit"; }
    grep -qE '^CONTINUUM_COMMIT=[0-9a-f]{40}  # github: tmux-plugins/tmux-continuum$' "$SCRIPTS_DIR/lib/pins.sh" || { good=false; echo "    CONTINUUM_COMMIT line format"; }
    local skip="packages macos fonts mise docker cargo neovim"
    out="$(run_install_script_stubbed "$SCRIPTS_DIR/install_libraries.sh" "git" ONLY_STUBS=1 LIBRARIES_SKIP="$skip")"
    [[ "$out" == *"git clone --quiet https://github.com/tmux-plugins/tmux-continuum TMP/home/.tmux/plugins/tmux-continuum"$'\n'"git -C TMP/home/.tmux/plugins/tmux-continuum "*"checkout --quiet $commit"$'\n'"exit=0" ]] || { good=false; echo "    pinned: $out"; }
    local box; box="$(mktemp -d)"
    ( export HOME="$box"
      # shellcheck source=/dev/null
      source "$SCRIPTS_DIR/install_libraries.sh"; set +e
      git() { if [[ "$1" == clone ]]; then mkdir -p "${*: -1}"; else return 1; fi; }
      install_tpm 2>/dev/null )
    [[ ! -e "$box/.tmux/plugins/tmux-continuum" ]] || { good=false; echo "    a continuum at the wrong commit was left behind"; }
    # an existing tpm does not stop continuum from being installed; an existing continuum is left alone
    mkdir -p "$box/.tmux/plugins/tpm"
    out="$(export HOME="$box"
        # shellcheck source=/dev/null
        source "$SCRIPTS_DIR/install_libraries.sh"; set +e; git() { echo "git $*"; }; install_tpm)"
    [[ "$out" == *"clone --quiet https://github.com/tmux-plugins/tmux-continuum"* && "$out" != *"/tpm "* ]] || { good=false; echo "    with tpm present: $out"; }
    mkdir -p "$box/.tmux/plugins/tmux-continuum"
    out="$(export HOME="$box"
        # shellcheck source=/dev/null
        source "$SCRIPTS_DIR/install_libraries.sh"; set +e; git() { echo "git $*"; }; install_tpm)"
    [[ -z "$out" ]] || { good=false; echo "    existing continuum touched: $out"; }
    rm -rf "$box"
    grep -qx "set -g @plugin 'tmux-plugins/tmux-continuum'" "$SCRIPTS_DIR/../.tmux.conf" || { good=false; echo "    .tmux.conf continuum @plugin line changed"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_libraries_neovim_restores_lockfile() {
    local desc="install_libraries.sh: the neovim step installs, then restores and cleans to lazy-lock.json (never Lazy sync/update); the repo's lockfile is put back and left unchanged; no config yet -> no nvim run; a failing pip install pynvim only warns"
    local script="$SCRIPTS_DIR/install_libraries.sh" repo_lock="$SCRIPTS_DIR/../.config/nvim/lazy-lock.json"
    local good=true box out before
    box="$(mktemp -d)"; before="$(cksum < "$repo_lock")"
    mkdir -p "$box/home/.config/nvim" "$box/bin"
    : > "$box/home/.config/nvim/init.lua"
    echo '{"old": "lock"}' > "$box/home/.config/nvim/lazy-lock.json"
    # nvim stub: logs its arguments and, like lazy.nvim, rewrites the lockfile
    # after every command; FAKE_RESTORE_FAILS makes the restore exit 1
    cat > "$box/bin/nvim" <<STUB
#!/bin/sh
echo "\$*" >> "$box/nvim.args"
echo '{"rewritten": 1}' > "\$HOME/.config/nvim/lazy-lock.json"
case "\$*" in *restore*) [ -n "\$FAKE_RESTORE_FAILS" ] && exit 1 ;; esac
exit 0
STUB
    printf '#!/bin/sh\nexit 0\n' > "$box/bin/pip"
    chmod +x "$box/bin/nvim" "$box/bin/pip"
    run_neovim_step() (
        export HOME="$box/home" PATH="$box/bin:$PATH"
        # shellcheck source=/dev/null
        source "$script"; set +e
        # as run_step runs it: a subshell with errexit on
        ( set -e; setup_neovim ) >/dev/null 2>&1
        echo "exit=$?"
    )
    out="$(run_neovim_step)"
    [[ "$out" == exit=0 && "$(sed -n 1p "$box/nvim.args")" == "--headless +Lazy! install +qa" ]] \
        && grep -q '^--headless +Lazy! restore +Lazy! clean .*has_errors.* +qa$' <<< "$(sed -n 2p "$box/nvim.args")" \
        || { good=false; echo "    sequence: $out $(cat "$box/nvim.args")"; }
    ! grep -qiE 'sync|update' "$box/nvim.args" || { good=false; echo "    Lazy sync/update was run"; }
    cmp -s "$repo_lock" "$box/home/.config/nvim/lazy-lock.json" || { good=false; echo "    host lockfile is not the repo's afterwards"; }
    [[ "$(cksum < "$repo_lock")" == "$before" ]] || { good=false; echo "    the repo's lazy-lock.json was changed"; }
    # a failed restore fails the step, and the lockfile is still put back
    rm -f "$box/nvim.args"
    out="$(export FAKE_RESTORE_FAILS=1; run_neovim_step)"
    [[ "$out" == exit=1 ]] && cmp -s "$repo_lock" "$box/home/.config/nvim/lazy-lock.json" || { good=false; echo "    failed restore: $out"; }
    # no synced config yet: nothing to restore into
    rm -rf "$box/home/.config/nvim" "$box/nvim.args"
    out="$(run_neovim_step)"
    [[ "$out" == exit=0 && ! -e "$box/nvim.args" ]] || { good=false; echo "    no config: $out"; }
    ! grep -qE 'Lazy! (sync|update)' "$script" || { good=false; echo "    Lazy sync/update still in the script"; }
    # pip refusing pynvim (PEP 668 on distro Python) is a warning: the
    # plugins are still restored and the step still succeeds
    mkdir -p "$box/home/.config/nvim"; : > "$box/home/.config/nvim/init.lua"
    printf '#!/bin/sh\nexit 1\n' > "$box/bin/pip"
    out="$(run_neovim_step)"
    [[ "$out" == exit=0 ]] && grep -q 'Lazy! restore' "$box/nvim.args" 2>/dev/null \
        || { good=false; echo "    failing pip stopped the restore: $out"; }
    rm -rf "$box"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

# run_docker_step [ENV=VALUE...]: runs install_libraries.sh's
# install_docker_linux with every command stubbed (via
# run_install_script_stubbed). FAKE_TTY=1 makes it count as interactive,
# FAKE_ANSWERS is what is typed (printf %b: one line per question). Prints the
# stubs' log with the step's own output mixed in, then "exit=N".
run_docker_step() {
    local box; box="$(mktemp -d)"
    cat > "$box/run.sh" <<'RUN'
source "$TARGET"
if [[ -n "${FAKE_TTY:-}" ]]; then is_interactive() { return 0; }; fi
printf '%b' "${FAKE_ANSWERS:-}" > "$HOME/answers"
install_docker_linux < "$HOME/answers" >> "$LOG" 2>&1
RUN
    run_install_script_stubbed "$box/run.sh" "sudo apt-get apt-cache curl gpg dpkg lsb_release" ONLY_STUBS=1 \
        TARGET="$SCRIPTS_DIR/install_libraries.sh" "$@"
    rm -rf "$box"
}

test_install_docker_asks_and_checks_key() {
    local desc="install_libraries.sh docker: removing containerd/runc and joining the docker group are asked on a tty and only printed when not interactive; Docker's apt key is written only when its fingerprint matches"
    local out good=true
    # (a stubbed command's log line starts a line, or follows the prompt
    # "[y/N] "; the commands the step prints are indented or follow "run: ")
    # not interactive: neither runs, both are printed; docker-ce still installs
    out="$(run_docker_step)"
    [[ "$out" != *$'\n'"sudo apt-get remove"* && "$out" != *$'\n'"sudo usermod"* && "$out" != *"[y/N]"* \
        && "$out" == *"run by hand: sudo apt-get remove -y docker docker-engine docker.io containerd runc"* \
        && "$out" == *"run by hand: sudo usermod -aG docker tester"* \
        && "$out" == *"sudo apt-get install -y docker-ce"* && "$out" == *"exit=0" ]] || { good=false; echo "    non-interactive: $out"; }
    # interactive, answered yes twice: both run
    out="$(run_docker_step FAKE_TTY=1 FAKE_ANSWERS='y\ny\n')"
    [[ "$out" == *"[y/N] sudo apt-get remove -y docker docker-engine docker.io containerd runc"$'\n'* \
        && "$out" == *"[y/N] sudo usermod -aG docker tester"$'\n'* && "$out" == *"exit=0" ]] || { good=false; echo "    yes: $out"; }
    # interactive, anything but yes (or no answer at all): neither runs
    out="$(run_docker_step FAKE_TTY=1 FAKE_ANSWERS='n\n')"
    [[ "$out" != *"[y/N] sudo"* && "$out" != *$'\n'"sudo apt-get remove"* && "$out" != *$'\n'"sudo usermod"* \
        && "$out" == *"Skipped. To do it later, run: sudo usermod -aG docker tester"* && "$out" == *"exit=0" ]] || { good=false; echo "    no: $out"; }
    # the key is checked with gpg before anything is written to the keyring
    out="$(run_docker_step)"
    [[ "$out" == *"gpg --batch --with-colons --show-keys "*"sudo gpg --batch --yes --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg"* ]] || { good=false; echo "    key check order: $out"; }
    # a key with another fingerprint: the step stops, no keyring, no repo, no docker-ce
    out="$(run_docker_step FAKE_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567)"
    [[ "$out" == *"fingerprint '0123456789ABCDEF0123456789ABCDEF01234567'"* && "$out" != *"--dearmor"* \
        && "$out" != *"docker.list"* && "$out" != *"docker-ce"* && "$out" == *"exit=1" ]] || { good=false; echo "    wrong key: $out"; }
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_sync_here_refuses_private_git_config() {
    local desc="sync_here.sh: a host git config with user./credential./url./http./gpg./include./sendemail./github./lfs./remote. keys or core.sshCommand is not copied into the repo (keys named, values never printed, how to move them shown); the rest of the sync still runs; a clean one is copied"
    local work good=true h repo out rc key name
    work="$(mktemp -d)"
    _sync_fake_linux "$work"
    h="$work/home"; repo="$work/repo"
    mkdir -p "$h/.config/git/hooks" "$repo"
    cp -R "$SCRIPTS_DIR" "$repo/scripts"; cp -R "$SCRIPTS_DIR/../.config" "$repo/.config"
    cp -R "$SCRIPTS_DIR/../.config/git/hooks/." "$h/.config/git/hooks/"
    echo "# edited on host" >> "$h/.config/git/hooks/pre-push"
    # key as set | key as git lists it (section and last part lower-cased)
    for key in "user.email|user.email" "credential.helper|credential.helper" \
        "url.git@github.com:.insteadOf|url.git@github.com:.insteadof" "http.extraHeader|http.extraheader" \
        "gpg.program|gpg.program" "include.path|include.path" "includeIf.gitdir:~/work/.path|includeif.gitdir:~/work/.path" \
        "sendemail.smtpPass|sendemail.smtppass" "github.user|github.user" "lfs.url|lfs.url" \
        "remote.origin.url|remote.origin.url" "core.sshCommand|core.sshcommand"; do
        name="${key#*|}"; key="${key%%|*}"
        cp "$SCRIPTS_DIR/../.config/git/config" "$h/.config/git/config"
        git config --file "$h/.config/git/config" "$key" "SECRET-VALUE"
        out="$(env PATH="$work/bin:$PATH" HOME="$h" XDG_CONFIG_HOME="$work/cfg" SYNC_SKIP=claude bash "$repo/scripts/sync_here.sh" --yes 2>&1)"; rc=$?
        cmp -s "$repo/.config/git/config" "$SCRIPTS_DIR/../.config/git/config" || { good=false; echo "    $key: copied into the repo"; }
        [[ "$out" == *"Not copying $h/.config/git/config"* && "$out" == *$'\n'"     $name"$'\n'* && "$out" == *"~/.gitconfig"* ]] \
            || { good=false; echo "    $key: not refused by name: $out"; }
        [[ "$out" != *SECRET-VALUE* && "$rc" -ne 0 ]] || { good=false; echo "    $key: value printed or exit 0 (rc=$rc)"; }
        grep -q '# edited on host' "$repo/.config/git/hooks/pre-push" || { good=false; echo "    $key: the rest of the git sync did not run"; }
    done
    # a config with only shared settings is copied as before
    cp "$SCRIPTS_DIR/../.config/git/config" "$h/.config/git/config"
    git config --file "$h/.config/git/config" pull.ff only
    env PATH="$work/bin:$PATH" HOME="$h" XDG_CONFIG_HOME="$work/cfg" SYNC_SKIP=claude bash "$repo/scripts/sync_here.sh" --yes >/dev/null 2>&1
    [[ "$(git config --file "$repo/.config/git/config" pull.ff)" == only ]] || { good=false; echo "    clean config not copied"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

# _sync_fake_linux WORK: WORK/bin gets a uname that reports plain Linux, so a
# sync run from a test is never treated as WSL and can't write to the real
# Windows profile; WORK/home is the HOME to sync into.
_sync_fake_linux() {
    mkdir -p "$1/bin" "$1/home"
    printf '#!/bin/sh\ncase "$1" in -r) echo 6.1.0-generic ;; *) echo Linux ;; esac\n' > "$1/bin/uname"
    chmod +x "$1/bin/uname"
}

test_sync_skip() {
    local desc="SYNC_SKIP (env or install.local.sh) keeps things out of both sync directions; an unknown name copies nothing; a work machine's CLAUDE.md never reaches the repo"
    local work good=true rc; work="$(mktemp -d)"
    _sync_fake_linux "$work"
    mkdir -p "$work/cfg/dot_files"
    echo 'SYNC_SKIP="claude nvim"' > "$work/cfg/dot_files/install.local.sh"
    # repo -> HOME with the file's SYNC_SKIP
    env -u SYNC_SKIP PATH="$work/bin:$PATH" HOME="$work/home" XDG_CONFIG_HOME="$work/cfg" bash "$SCRIPTS_DIR/sync_to_host.sh" --yes >/dev/null 2>&1
    [[ -f "$work/home/.config/zsh/00-env.zsh" && -f "$work/home/.zshrc" ]] || { good=false; echo "    zsh not synced"; }
    [[ ! -e "$work/home/.claude" && ! -e "$work/home/.config/nvim" ]] || { good=false; echo "    skipped claude/nvim were synced"; }
    # the environment wins: an empty SYNC_SKIP syncs claude
    env PATH="$work/bin:$PATH" HOME="$work/home" XDG_CONFIG_HOME="$work/cfg" SYNC_SKIP= bash "$SCRIPTS_DIR/sync_to_host.sh" --yes >/dev/null 2>&1
    [[ -f "$work/home/.claude/CLAUDE.md" ]] || { good=false; echo "    empty env SYNC_SKIP should win over the file"; }
    # a typo stops the run before anything is copied
    mkdir -p "$work/home2"
    env PATH="$work/bin:$PATH" HOME="$work/home2" XDG_CONFIG_HOME="$work/cfg" SYNC_SKIP="cluade" bash "$SCRIPTS_DIR/sync_to_host.sh" --yes >/dev/null 2>&1; rc=$?
    [[ "$rc" == 1 && -z "$(ls -A "$work/home2")" ]] || { good=false; echo "    unknown name: rc=$rc, home2: $(ls -A "$work/home2")"; }

    # HOME -> repo, on a copy of the repo: a work CLAUDE.md stays out of it
    local repo="$work/repo"; mkdir -p "$repo"
    cp -R "$SCRIPTS_DIR" "$repo/scripts"; cp -R "$SCRIPTS_DIR/../claude" "$repo/claude"
    local before; before="$(cksum < "$repo/claude/CLAUDE.md")"
    echo "WORK-ONLY INSTRUCTIONS" > "$work/home/.claude/CLAUDE.md"
    env -u SYNC_SKIP PATH="$work/bin:$PATH" HOME="$work/home" XDG_CONFIG_HOME="$work/cfg" bash "$repo/scripts/sync_here.sh" --yes >/dev/null 2>&1
    [[ "$(cksum < "$repo/claude/CLAUDE.md")" == "$before" ]] || { good=false; echo "    sync_here copied a skipped CLAUDE.md into the repo"; }
    # control: without the skip it is copied, so the check above can fail
    env PATH="$work/bin:$PATH" HOME="$work/home" XDG_CONFIG_HOME="$work/cfg" SYNC_SKIP= bash "$repo/scripts/sync_here.sh" --yes >/dev/null 2>&1
    grep -q 'WORK-ONLY' "$repo/claude/CLAUDE.md" || { good=false; echo "    control: sync_here did not copy CLAUDE.md without the skip"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_sync_clears_stale_caches() {
    local desc="sync_to_host clears the caches built from what it replaced (zsh init caches, completion dump, sheldon lock, nvim bytecode), only for units whose content changed (not skipped ones, not mtime-only), nothing in --dry-run; restores nvim plugins on an nvim change (install first, then restore + clean, keeping the repo's lockfile) and reports a failed restore"
    local work good=true out rc h; work="$(mktemp -d)"
    _sync_fake_linux "$work"
    h="$work/home"
    local -a stale=(
        "$h/.cache/zsh/sheldon-source.zsh" "$h/.cache/zsh/starship-init.zsh"
        "$h/.cache/zsh/zoxide-init.zsh" "$h/.cache/zsh/fzf-init.zsh"
        "$h/.config/zsh/.zcompdump" "$h/.config/zsh/.zcompdump.zwc"
        "$h/.local/share/sheldon/plugins.lock" "$h/.cache/nvim/luac/x.luac"
    )
    seed() {
        local f
        for f in "${stale[@]}" "$h/.cache/zsh/python_modules"; do mkdir -p "$(dirname "$f")"; echo old > "$f"; done
    }
    left() {   # prints the stale paths still present
        local f
        for f in "${stale[@]}"; do [[ -e "$f" ]] && echo "$f"; done
    }
    nleft() { local n; n="$(left | wc -l)"; echo $((n)); }   # BSD wc pads the count
    # openrsync compares directories, but a single file whose mtime alone
    # differs still counts as changed (.zshrc below), so its extra clearing
    # is allowed; the caches of what did change must go with either rsync.
    local precise=true
    if grep -qi '^openrsync' <<< "$(rsync --version 2>&1)"; then precise=false; fi
    run() { env PATH="$work/bin:$PATH" HOME="$h" XDG_CONFIG_HOME="$work/cfg" "$@" bash "$SCRIPTS_DIR/sync_to_host.sh" --yes 2>&1; }

    seed
    out="$(env PATH="$work/bin:$PATH" HOME="$h" XDG_CONFIG_HOME="$work/cfg" SYNC_SKIP=claude bash "$SCRIPTS_DIR/sync_to_host.sh" --dry-run --yes 2>&1)"
    [[ "$(nleft)" == "${#stale[@]}" && "$out" == *"Would clear the zsh startup cache"* ]] || { good=false; echo "    dry run removed something or said nothing: $(nleft) left: $out"; }

    # Also the first real sync into this $HOME: nothing to back up, and
    # that must still exit 0 (main() used to end on a false `[[ ]] && echo`).
    out="$(run SYNC_SKIP="zsh zshrc zshenv sheldon nvim claude")"; rc=$?
    [[ "$(nleft)" == "${#stale[@]}" ]] || { good=false; echo "    skipped units' caches were cleared"; }
    [[ "$rc" == 0 ]] || { good=false; echo "    successful sync with no backups exited $rc"; }

    out="$(run SYNC_SKIP=claude)"; rc=$?
    [[ -z "$(left)" && "$rc" == 0 ]] || { good=false; echo "    left after sync (rc=$rc): $(left)"; }
    [[ -f "$h/.cache/zsh/python_modules" ]] || { good=false; echo "    an unrelated cache was removed"; }

    # Nothing differs from the repo now: a re-run keeps every cache, even
    # with a file whose mtime alone differs.
    seed
    touch -t 200101010000 "$h/.zshrc"
    out="$(run SYNC_SKIP=claude)"
    if $precise; then
        [[ "$(nleft)" == "${#stale[@]}" && "$out" != *"🧹"* ]] || { good=false; echo "    unchanged sync cleared: $(nleft) left"; }
    fi
    # Only sheldon's config differs: its lock and source cache go, the other zsh caches stay.
    seed
    echo '# host edit' >> "$h/.config/sheldon/plugins.toml"
    run SYNC_SKIP=claude >/dev/null
    [[ ! -e "$h/.local/share/sheldon/plugins.lock" && ! -e "$h/.cache/zsh/sheldon-source.zsh" ]] || { good=false; echo "    sheldon change kept its caches: $(left)"; }
    if $precise; then
        [[ -e "$h/.cache/zsh/starship-init.zsh" && -e "$h/.config/zsh/.zcompdump" ]] || { good=false; echo "    sheldon-only change cleared others: $(left)"; }
    fi

    # Neovim plugins: restored when the nvim config changed and lazy.nvim is
    # installed; a failed restore is counted.
    mkdir -p "$h/.local/share/nvim/lazy/lazy.nvim"
    # like lazy.nvim, every run rewrites the config's lockfile
    printf '#!/bin/sh\necho "$@" >> "%s/nvim.args"\necho rewritten > "$HOME/.config/nvim/lazy-lock.json"\nexit "${FAKE_NVIM_RC:-0}"\n' "$work" > "$work/bin/nvim"
    chmod +x "$work/bin/nvim"
    run SYNC_SKIP=claude >/dev/null
    [[ ! -e "$work/nvim.args" ]] || { good=false; echo "    restore ran with no nvim change"; }
    echo stale > "$h/.config/nvim/stale.lua"
    out="$(run SYNC_SKIP=claude)"; rc=$?
    # install the missing plugins first, then restore + clean; the repo's lockfile is put back
    [[ "$(sed -n 1p "$work/nvim.args" 2>/dev/null)" == "--headless +Lazy! install +qa" ]] \
        && grep -q '^--headless +Lazy! restore +Lazy! clean ' <<< "$(sed -n 2p "$work/nvim.args")" \
        && [[ "$rc" == 0 && "$out" == *"Plugins match lazy-lock.json"* ]] \
        && cmp -s "$h/.config/nvim/lazy-lock.json" "$SCRIPTS_DIR/../.config/nvim/lazy-lock.json" \
        || { good=false; echo "    restore not run in order or lockfile not put back (rc=$rc): $(cat "$work/nvim.args" 2>/dev/null)"; }
    echo stale > "$h/.config/nvim/stale.lua"
    out="$(run SYNC_SKIP=claude FAKE_NVIM_RC=1)"; rc=$?
    [[ "$rc" == 1 && "$out" == *"Plugin restore failed"* ]] || { good=false; echo "    failed restore not reported (rc=$rc)"; }
    rm -f "$work/nvim.args"
    echo stale > "$h/.config/nvim/stale.lua"
    run SYNC_SKIP="claude nvim" >/dev/null
    [[ ! -e "$work/nvim.args" ]] || { good=false; echo "    restore ran with nvim skipped"; }

    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_install_libraries_fonts() {
    local desc="install_libraries.sh: the fonts step installs only missing preset fonts where Alacritty runs: a pinned, checked archive on Linux (refused on a checksum mismatch), the Windows font folder plus registry under WSL, Homebrew casks on macOS; nothing without Alacritty"
    local script="$SCRIPTS_DIR/install_libraries.sh" work good=true out; work="$(mktemp -d)"
    # fixture archives laid out like the real ones
    mkdir -p "$work/src/fira" "$work/src/MoralerspaceHW_v2.0.0" "$work/bin" "$work/fonts" "$work/sys"
    local f
    for f in Regular Bold Light Medium Retina SemiBold; do echo "fira $f" > "$work/src/fira/FiraCodeNerdFont-$f.ttf"; done
    echo mono > "$work/src/fira/FiraCodeNerdFontMono-Regular.ttf"
    for f in Regular Bold Italic BoldItalic; do echo "neon $f" > "$work/src/MoralerspaceHW_v2.0.0/MoralerspaceNeonHW-$f.ttf"; done
    echo argon > "$work/src/MoralerspaceHW_v2.0.0/MoralerspaceArgonHW-Regular.ttf"
    tar -cJf "$work/FiraCode.tar.xz" -C "$work/src/fira" .
    ( cd "$work/src" && zip -qr "$work/MoralerspaceHW_v2.0.0.zip" MoralerspaceHW_v2.0.0 )
    printf '#!/bin/sh\nprintf "%%s\\n" "$(basename "$0") $*" >> "%s/log"\n' "$work" > "$work/bin/_log"; chmod +x "$work/bin/_log"
    for f in alacritty alacritty.exe reg.exe brew fc-cache; do ln -s _log "$work/bin/$f"; done
    cat > "$work/bin/wslpath" <<'STUB'
#!/bin/sh
printf 'C:\\fonts\\%s\n' "$(basename "$2")"
STUB
    chmod +x "$work/bin/wslpath"
    # count_fonts PREFIX: how many files in the install dir start with PREFIX
    count_fonts() { local f n=0; for f in "$work/fonts/$1"*; do [[ -e "$f" ]] && n=$((n + 1)); done; echo "$n"; }
    # run_fonts OS IS_WSL: install_fonts with the fixtures, prints the log and the fonts dir
    run_fonts() {
        : > "$work/log"
        (
            export PATH="$work/bin:$PATH"
            source "$script"
            # shellcheck disable=SC2034  # read by install_fonts
            OS="$1" IS_WSL="$2" FONTS_DIRS="$work/fonts:$work/sys"
            # shellcheck disable=SC2034  # read by install_fonts
            FIRACODE_URL="file://$work/FiraCode.tar.xz" MORALERSPACE_URL="file://$work/MoralerspaceHW_v2.0.0.zip"
            # shellcheck disable=SC2034  # read by install_fonts
            FIRACODE_SHA256="${3:-$(sha256_of "$work/FiraCode.tar.xz")}"
            # shellcheck disable=SC2034  # read by install_fonts
            MORALERSPACE_SHA256="$(sha256_of "$work/MoralerspaceHW_v2.0.0.zip")"
            set +e; (set -e; install_fonts) >/dev/null 2>&1; echo "rc=$?"
        )
        cat "$work/log"; ls "$work/fonts"
    }
    # Linux: both presets' files and nothing else, then the font cache
    out="$(run_fonts Linux false)"
    [[ "$out" == *"rc=0"* && "$(count_fonts '')" == 10 && "$out" == *"fc-cache -f $work/fonts"* \
        && "$out" != *Mono* && "$out" != *Argon* && "$out" != *reg.exe* ]] || { good=false; echo "    linux: $out"; }
    grep -qx 'fira Bold' "$work/fonts/FiraCodeNerdFont-Bold.ttf" || { good=false; echo "    linux: wrong file content"; }
    # installed already (here, or in another font dir): nothing downloaded
    rm -f "$work/fonts/"*; echo x > "$work/sys/FiraCodeNerdFont-Regular.ttf"
    out="$(run_fonts Linux false)"
    [[ "$out" == *"rc=0"* && "$(count_fonts FiraCode)" == 0 && "$(count_fonts Moralerspace)" == 4 ]] || { good=false; echo "    skip installed: $out"; }
    # a checksum mismatch installs nothing of that font and fails the step
    rm -f "${work:?}/fonts/"* "${work:?}/sys/"*
    out="$(run_fonts Linux false deadbeef)"
    [[ "$out" == *"rc=1"* && "$(count_fonts FiraCode)" == 0 ]] || { good=false; echo "    checksum: $out"; }
    # WSL: copied to the Windows font folder and registered, one value per file
    rm -f "$work/fonts/"*
    out="$(run_fonts Linux true)"
    [[ "$out" == *"rc=0"* && "$(grep -c '^reg.exe add' <<< "$out")" == 10 && "$out" != *fc-cache* \
        && "$out" == *'/v FiraCodeNerdFont-Bold (TrueType) /t REG_SZ /d C:\fonts\FiraCodeNerdFont-Bold.ttf /f'* ]] || { good=false; echo "    wsl: $out"; }
    # macOS: the casks, except for a font that is already there
    rm -f "$work/fonts/"*; echo x > "$work/fonts/MoralerspaceNeonHW-Regular.ttf"
    out="$(run_fonts Darwin false)"
    [[ "$out" == *"rc=0"* && "$out" == *"brew install --cask font-fira-code-nerd-font"* && "$out" != *font-moralerspace-hw* ]] || { good=false; echo "    darwin: $out"; }
    # no Alacritty on Linux: nothing at all
    rm -f "$work/fonts/"* "$work/bin/alacritty"
    out="$(run_fonts Linux false)"
    [[ "$out" == "rc=0" ]] || { good=false; echo "    no alacritty: $out"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_alacritty_font_presets() {
    local desc="Alacritty font: alacritty.toml has no [font] and imports font.toml; sync_to_host writes the OS default preset (firacode on macOS, moralerspace elsewhere) or ALACRITTY_FONT's, from env or install.local.sh; an unknown preset copies nothing; sync_here never pulls font.toml back"
    local root="$SCRIPTS_DIR/.." work good=true rc name out; work="$(mktemp -d)"
    grep -q '^\[font' "$root/alacritty/alacritty.toml" && { good=false; echo "    base sets [font]: it would beat the preset"; }
    grep -qx 'import = \["font.toml"\]' "$root/alacritty/alacritty.toml" || { good=false; echo "    base does not import font.toml"; }
    for name in moralerspace firacode; do
        grep -q '^family = ' "$root/alacritty/fonts/$name.toml" || { good=false; echo "    preset $name has no family"; }
    done
    # the default per OS, and the override
    out="$(
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_to_host.sh --yes >/dev/null
        unset ALACRITTY_FONT
        OS=Darwin; printf '%s ' "$(alacritty_font_name)"
        OS=Linux; printf '%s ' "$(alacritty_font_name)"
        ALACRITTY_FONT=firacode; printf '%s ' "$(alacritty_font_name)"
        check_alacritty_font && printf 'valid '
        ALACRITTY_FONT=comic; check_alacritty_font 2>/dev/null || printf 'invalid '
        # shellcheck disable=SC2034  # read by check_alacritty_font
        ALACRITTY_FONT="firacode moralerspace"; check_alacritty_font 2>/dev/null || printf 'invalid'
    )"
    [[ "$out" == "firacode moralerspace firacode valid invalid invalid" ]] || { good=false; echo "    selection: $out"; }
    # a full native sync writes the preset next to alacritty.toml
    _sync_fake_linux "$work"
    env -u ALACRITTY_FONT -u SYNC_SKIP PATH="$work/bin:$PATH" HOME="$work/home" XDG_CONFIG_HOME="$work/cfg" bash "$SCRIPTS_DIR/sync_to_host.sh" --yes >/dev/null 2>&1
    cmp -s "$work/home/.config/alacritty/font.toml" "$root/alacritty/fonts/moralerspace.toml" || { good=false; echo "    Linux default not moralerspace"; }
    cmp -s "$work/home/.config/alacritty/alacritty.toml" "$root/alacritty/alacritty.toml" || { good=false; echo "    alacritty.toml not synced"; }
    # install.local.sh picks the preset; the environment wins over it
    mkdir -p "$work/cfg/dot_files"
    echo 'ALACRITTY_FONT=firacode' > "$work/cfg/dot_files/install.local.sh"
    env -u ALACRITTY_FONT -u SYNC_SKIP PATH="$work/bin:$PATH" HOME="$work/home" XDG_CONFIG_HOME="$work/cfg" bash "$SCRIPTS_DIR/sync_to_host.sh" --yes >/dev/null 2>&1
    cmp -s "$work/home/.config/alacritty/font.toml" "$root/alacritty/fonts/firacode.toml" || { good=false; echo "    install.local.sh ALACRITTY_FONT ignored"; }
    env -u SYNC_SKIP PATH="$work/bin:$PATH" HOME="$work/home" XDG_CONFIG_HOME="$work/cfg" ALACRITTY_FONT=moralerspace bash "$SCRIPTS_DIR/sync_to_host.sh" --yes >/dev/null 2>&1
    cmp -s "$work/home/.config/alacritty/font.toml" "$root/alacritty/fonts/moralerspace.toml" || { good=false; echo "    env ALACRITTY_FONT should win over the file"; }
    # a typo stops the run before anything is copied
    mkdir -p "$work/home2"
    env -u SYNC_SKIP PATH="$work/bin:$PATH" HOME="$work/home2" XDG_CONFIG_HOME="$work/cfg" ALACRITTY_FONT=comic bash "$SCRIPTS_DIR/sync_to_host.sh" --yes >/dev/null 2>&1; rc=$?
    [[ "$rc" == 1 && -z "$(ls -A "$work/home2")" ]] || { good=false; echo "    unknown preset: rc=$rc, home2: $(ls -A "$work/home2")"; }
    # sync_here leaves the presets alone, even when font.toml was edited
    local repo="$work/repo"; mkdir -p "$repo"
    cp -R "$SCRIPTS_DIR" "$repo/scripts"; cp -R "$root/alacritty" "$repo/alacritty"
    echo '# edited' >> "$work/home/.config/alacritty/font.toml"
    env -u SYNC_SKIP PATH="$work/bin:$PATH" HOME="$work/home" XDG_CONFIG_HOME="$work/cfg" bash "$repo/scripts/sync_here.sh" --yes >/dev/null 2>&1
    diff -r "$repo/alacritty" "$root/alacritty" >/dev/null || { good=false; echo "    sync_here changed alacritty/: $(diff -r "$repo/alacritty" "$root/alacritty")"; }
    [[ ! -e "$repo/alacritty/font.toml" ]] || { good=false; echo "    sync_here pulled font.toml"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_wsl_alacritty_fragment_has_no_user() {
    local desc="alacritty-wsl.toml names no user: sync_to_host writes the syncing user into the Windows config, and sync_here strips exactly that fragment back off"
    local root="$SCRIPTS_DIR/.." work good=true out; work="$(mktemp -d)"
    grep -qx 'program = "wsl -u {{USER}}"' "$root/alacritty/alacritty-wsl.toml" || { good=false; echo "    fragment should use {{USER}}"; }
    mkdir -p "$work/profile" "$work/home"
    out="$(
        export HOME="$work/home" USER=someone
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_to_host.sh --yes >/dev/null
        # shellcheck disable=SC2034  # read by sync_windows_alacritty
        BACKUP_ROOT="$work/backup"
        sync_windows_alacritty "$work/profile" >/dev/null
        echo "$FAILURES"
    )"
    local win="$work/profile/AppData/Roaming/alacritty/alacritty.toml"
    if [[ "$out" != 0 ]] || ! grep -qx 'program = "wsl -u someone"' "$win" || grep -q '{{USER}}' "$win" \
        || [[ "$(grep -c someone "$win")" != 1 ]]; then
        good=false; echo "    Windows config: failures=$out, $(grep program "$win" 2>/dev/null)"
    fi
    cmp -s <(head -c "$(wc -c < "$root/alacritty/alacritty.toml")" "$win") "$root/alacritty/alacritty.toml" || { good=false; echo "    base not at the start of the Windows config"; }
    # back again: edit the base part on "Windows", then pull it into a repo copy
    { cat "$root/alacritty/alacritty.toml"; echo '# edited on Windows'; } > "$work/expected.toml"
    { cat "$work/expected.toml"; tail -c "$(( $(wc -c < "$win") - $(wc -c < "$root/alacritty/alacritty.toml") ))" "$win"; } > "$work/win.toml"
    cp "$root/alacritty/alacritty.toml" "$work/base.toml"
    out="$(
        export HOME="$work/home" USER=someone
        cd "$SCRIPTS_DIR" || exit 1
        source ./sync_here.sh --yes >/dev/null
        # shellcheck disable=SC2034  # read by pull_windows_alacritty
        BACKUP_ROOT="$work/backup2"
        render_wsl_alacritty_fragment "$root/alacritty/alacritty-wsl.toml" "$work/frag"
        pull_windows_alacritty "$work/win.toml" "$work/base.toml" "$work/frag" >/dev/null
        echo "$FAILURES"
    )"
    [[ "$out" == 0 ]] && cmp -s "$work/base.toml" "$work/expected.toml" || { good=false; echo "    round trip: failures=$out"; }
    rm -rf "$work"
    if $good; then ok "$desc"; else fail "$desc"; fi
}

echo "== sync_to_host.sh / sync_here.sh / nvim / starship fixes =="
test_openrsync_detection_and_delete_still_works
test_manual_backup_runs_under_openrsync
test_backup_opts_skips_combo_under_openrsync
test_backup_opts_still_set_under_gnu_rsync
test_guarded_empty_array_expansion
test_guarded_nonempty_array_expansion
test_plain_expansion_would_have_failed
test_nvim_local_hook_exists
test_nvim_local_dir_gitignored
test_sync_scripts_exclude_nvim_local
test_sync_common_args_and_confirm
test_platform_lib_detects_os
test_platform_lib_win_env_path
test_platform_lib_win_which
test_install_zsh_tools_command_sequence
test_install_zsh_tools_runs_first_on_fresh_machine
test_install_zsh_tools_survives_restricted_machine
test_install_zsh_tools_machine_local_settings
test_min_versions_lib
test_install_zsh_tools_enforces_min_versions
test_install_zsh_tools_path_order_matches_zsh
test_install_zsh_tools_linux_uses_apt_not_brew
test_install_libraries_command_sequence
test_install_libraries_steps
test_install_libraries_macos_extras
test_install_win32yank_verifies_checksum
test_install_zsh_tools_installs_delta
test_install_zsh_tools_installs_gitleaks
test_install_gitleaks_release_verifies_checksum
test_release_installers_pinned_and_checked
test_pins_file_format
test_cargo_installs_locked_and_pinned
test_install_tpm_pinned_commit
test_install_continuum_pinned_commit
test_install_libraries_neovim_restores_lockfile
test_install_docker_asks_and_checks_key
test_sync_here_refuses_private_git_config
test_local_settings_lib
test_sync_skip
test_sync_clears_stale_caches
test_sync_restores_windows_nvim_plugins
test_wsl_alacritty_fragment_has_no_user
test_alacritty_font_presets
test_install_libraries_fonts
test_starship_session_format_lib
test_shellcheck_clean
test_git_config_is_identity_free
test_git_config_loses_to_home_gitconfig
test_git_config_synced_both_ways
test_git_config_sets_hooks_path
test_tmux_local_include
test_nvim_local_plugins_override
test_claude_statusline_merge
test_claude_statusline_extract
test_claude_sync_round_trip
test_claude_hagent_sync
test_claude_git_guard_sync
test_claude_work_machine_sync
test_claude_statusline_shows_effort
test_claude_statusline_cache_hint
test_claude_repo_files_publishable
test_claude_usage_report_runs_without_config
test_portfolio_listing
test_managed_block_merge
test_zshenv_block_content
test_starship_command_timeout
test_pull_alacritty_strips_wsl_fragment
test_pull_alacritty_refuses_unsplittable_file
test_pull_alacritty_dry_run_writes_nothing

echo ""
echo "== security hardening fixes =="
test_brew_prefix_checks_binary_not_dir
test_sheldon_plugins_pinned
test_gitignore_blocks_credential_paths
test_zsh_history_permissions_hardened
test_starship_cache_files_created_private
test_workflows_least_privilege_and_pinned
test_starship_separator_independent_of_sessions
test_starship_first_render_shows_everything
test_session_cache_cold_render_never_blocks

echo ""
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
