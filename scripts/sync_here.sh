#!/usr/bin/env bash

# Sync configuration files from $HOME to dotfiles repository
# Usage: ./sync_here.sh [--dry-run] [--yes]
#
# Safety: uses rsync --delete to converge the repo onto $HOME, so it
# prompts for confirmation first (skip with --yes) and backs up anything
# it would delete/overwrite into a timestamped dir instead of destroying it.
# A missing/failed individual sync is reported and skipped rather than
# aborting the whole run; the script still exits non-zero overall if
# anything failed (see FAILURES below).
# SYNC_SKIP (see sync_to_host.sh) leaves the same things out in this
# direction, so e.g. a work machine's ~/.claude/CLAUDE.md never reaches the
# repo.

set -uo pipefail

# Get script directory (repository root)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/sync_common.sh
source "$SCRIPT_DIR/lib/sync_common.sh"

parse_sync_args "$@"
print_dry_run_banner "No files will be copied"

FAILURES=0

# Function to sync with logging (removes files not in source). Extra
# rsync flags, if any, are passed as trailing arguments (not a single
# string) so nothing needs to be word-split back apart.
sync_file() {
    local src="$1" dest="$2"
    shift 2
    local -a extra_opts=("$@")

    if [[ ! -e "$src" ]]; then
        echo "⚠️  Source not found: $src — skipping"
        FAILURES=$((FAILURES + 1))
        return
    fi

    local icon="📄"
    [[ -d "$src" ]] && icon="📁"

    local rsync_opts=(-a --delete)
    echo ""
    if $DRY_RUN; then
        rsync_opts+=(--dry-run)
        echo "$icon Would sync: $src -> $dest"
    else
        echo "$icon Syncing: $src -> $dest"
    fi

    # Create destination parent directory if needed (skipped in dry-run —
    # a preview shouldn't create real directories as a side effect)
    $DRY_RUN || mkdir -p "$(dirname "$dest")"

    local -a BACKUP_OPTS
    backup_opts_for "$(basename "$dest")"
    manual_backup_if_openrsync "$dest" "$(basename "$dest")"

    # Use rsync with --delete to remove files not in source. BACKUP_OPTS/
    # extra_opts use the ${arr[@]+"${arr[@]}"} guard, not a plain
    # "${arr[@]}", because bash 3.2 (macOS's default /bin/bash) treats an
    # empty array's [@] expansion as an unbound variable under `set -u` —
    # this array is legitimately empty whenever RSYNC_IS_OPENRSYNC is true
    # or this call passed no extra flags.
    local ok=true
    if [[ -d "$src" ]]; then
        # For directories, sync contents and remove extra files
        rsync "${rsync_opts[@]}" "${COMMON_EXCLUDES[@]}" ${BACKUP_OPTS[@]+"${BACKUP_OPTS[@]}"} ${extra_opts[@]+"${extra_opts[@]}"} -v "$src/" "$dest/" || ok=false
    else
        # For individual files, just sync the file
        rsync "${rsync_opts[@]}" ${BACKUP_OPTS[@]+"${BACKUP_OPTS[@]}"} ${extra_opts[@]+"${extra_opts[@]}"} -v "$src" "$dest" || ok=false
    fi

    if $ok; then
        if $DRY_RUN; then
            echo "   ✓ Dry-run completed"
        else
            echo "   ✓ Synced successfully"
        fi
    else
        echo "   ✗ Sync failed"
        FAILURES=$((FAILURES + 1))
    fi
}

# Pulls the Windows-native Alacritty config back into the repo's base file.
# sync_to_host.sh writes that file as base + alacritty-wsl.toml concatenated,
# so it can be split again only if it still ends with the fragment verbatim.
# If it doesn't (fragment edited by hand on the Windows side, or the file was
# replaced), refuse rather than guess — pulling a half-merged file into the
# base would leak the WSL-only `program = "wsl ..."` into native Linux/macOS
# configs and break Alacritty there.
pull_windows_alacritty() {
    local win_file="$1" base_file="$2" frag_file="$3"

    if [[ ! -f "$win_file" ]]; then
        echo "⚠️  Source not found: $win_file — skipping"
        FAILURES=$((FAILURES + 1))
        return
    fi
    if [[ ! -f "$frag_file" ]]; then
        echo "⚠️  WSL fragment missing: $frag_file — skipping"
        FAILURES=$((FAILURES + 1))
        return
    fi

    echo ""
    if $DRY_RUN; then
        echo "📄 Would sync: $win_file -> $base_file (WSL fragment stripped)"
    else
        echo "📄 Syncing: $win_file -> $base_file (WSL fragment stripped)"
    fi

    local total frag_len
    total="$(wc -c < "$win_file" | tr -d ' ')"
    frag_len="$(wc -c < "$frag_file" | tr -d ' ')"

    if (( total < frag_len )) || ! tail -c "$frag_len" "$win_file" | cmp -s - "$frag_file"; then
        echo "   ✗ $win_file does not end with $(basename "$frag_file") — can't split it safely."
        echo "     Edit alacritty/alacritty.toml in the repo and run sync_to_host.sh instead."
        FAILURES=$((FAILURES + 1))
        return
    fi

    local tmp_file="$base_file.tmp.$$"
    if ! head -c "$((total - frag_len))" "$win_file" > "$tmp_file"; then
        echo "   ✗ Sync failed"
        rm -f "$tmp_file"
        FAILURES=$((FAILURES + 1))
        return
    fi

    if [[ -f "$base_file" ]] && cmp -s "$tmp_file" "$base_file"; then
        echo "   ✓ Already up to date"
        rm -f "$tmp_file"
        return
    fi

    if $DRY_RUN; then
        diff -u "$base_file" "$tmp_file" | sed 's/^/   /'
        echo "   ✓ Dry-run completed"
        rm -f "$tmp_file"
        return
    fi

    if [[ -f "$base_file" ]]; then
        mkdir -p "$BACKUP_ROOT/alacritty_repo" 2>/dev/null || true
        cp -p "$base_file" "$BACKUP_ROOT/alacritty_repo/alacritty.toml" 2>/dev/null || true
    fi
    if mv -f "$tmp_file" "$base_file"; then
        echo "   ✓ Synced successfully"
    else
        echo "   ✗ Sync failed"
        rm -f "$tmp_file"
        FAILURES=$((FAILURES + 1))
    fi
}

# Claude Code user-scope config, the reverse of sync_to_host.sh's
# sync_claude_config. Each piece is optional: a host that has no
# ~/.claude/CLAUDE.md or no statusLine configured is skipped, not a failure.
pull_claude_config() {
    local claude_dir="$HOME/.claude" unit_dir="$HOME/.config/systemd/user" unit rc=0
    if ! sync_skipped claude-md && [[ -f "$claude_dir/CLAUDE.md" ]]; then
        sync_file "$claude_dir/CLAUDE.md" "$REPO_DIR/claude/CLAUDE.md"
    fi
    [[ -f "$claude_dir/statusline-command.sh" ]] && sync_file "$claude_dir/statusline-command.sh" "$REPO_DIR/claude/statusline-command.sh"
    [[ -f "$claude_dir/scripts/usage_report.py" ]] && sync_file "$claude_dir/scripts/usage_report.py" "$REPO_DIR/claude/scripts/usage_report.py"
    [[ -f "$claude_dir/skills/usage-tuning/SKILL.md" ]] && sync_file "$claude_dir/skills/usage-tuning/SKILL.md" "$REPO_DIR/claude/skills/usage-tuning/SKILL.md"
    # hagent. herdr's own skill is generated on the host and is not pulled.
    [[ -f "$claude_dir/scripts/hagent.py" ]] && sync_file "$claude_dir/scripts/hagent.py" "$REPO_DIR/claude/scripts/hagent.py"
    [[ -f "$claude_dir/scripts/pyrun" ]] && sync_file "$claude_dir/scripts/pyrun" "$REPO_DIR/claude/scripts/pyrun"
    [[ -f "$claude_dir/skills/herdr-agents/SKILL.md" ]] && sync_file "$claude_dir/skills/herdr-agents/SKILL.md" "$REPO_DIR/claude/skills/herdr-agents/SKILL.md"
    for unit in hagent-clean.service hagent-clean.timer; do
        [[ -f "$unit_dir/$unit" ]] && sync_file "$unit_dir/$unit" "$REPO_DIR/claude/systemd/$unit"
    done
    # Only our hooks; other files in ~/.claude/hooks belong to other tools.
    [[ -f "$claude_dir/hooks/git_guard.py" ]] && sync_file "$claude_dir/hooks/git_guard.py" "$REPO_DIR/claude/hooks/git_guard.py"
    [[ -f "$claude_dir/hooks/lint_on_edit.py" ]] && sync_file "$claude_dir/hooks/lint_on_edit.py" "$REPO_DIR/claude/hooks/lint_on_edit.py"
    # The host copy's mode (often 777/600) must not leak into the repo.
    if ! $DRY_RUN; then
        [[ -f "$REPO_DIR/claude/CLAUDE.md" ]] && chmod 644 "$REPO_DIR/claude/CLAUDE.md"
        [[ -f "$REPO_DIR/claude/statusline-command.sh" ]] && chmod 755 "$REPO_DIR/claude/statusline-command.sh"
        [[ -f "$REPO_DIR/claude/scripts/usage_report.py" ]] && chmod 755 "$REPO_DIR/claude/scripts/usage_report.py"
        [[ -f "$REPO_DIR/claude/skills/usage-tuning/SKILL.md" ]] && chmod 644 "$REPO_DIR/claude/skills/usage-tuning/SKILL.md"
        [[ -f "$REPO_DIR/claude/scripts/hagent.py" ]] && chmod 755 "$REPO_DIR/claude/scripts/hagent.py"
        [[ -f "$REPO_DIR/claude/scripts/pyrun" ]] && chmod 755 "$REPO_DIR/claude/scripts/pyrun"
        [[ -f "$REPO_DIR/claude/skills/herdr-agents/SKILL.md" ]] && chmod 644 "$REPO_DIR/claude/skills/herdr-agents/SKILL.md"
        [[ -f "$REPO_DIR/claude/hooks/git_guard.py" ]] && chmod 755 "$REPO_DIR/claude/hooks/git_guard.py"
        [[ -f "$REPO_DIR/claude/hooks/lint_on_edit.py" ]] && chmod 755 "$REPO_DIR/claude/hooks/lint_on_edit.py"
        for unit in hagent-clean.service hagent-clean.timer; do
            [[ -f "$REPO_DIR/claude/systemd/$unit" ]] && chmod 644 "$REPO_DIR/claude/systemd/$unit"
        done
    fi
    echo ""
    echo "📄 Syncing: $claude_dir/settings.json statusLine -> claude/statusline.json"
    extract_claude_statusline "$claude_dir/settings.json" "$REPO_DIR/claude/statusline.json" || rc=$?
    [[ "$rc" -eq 1 ]] && FAILURES=$((FAILURES + 1))
    return 0
}

# The keys a shared git config must never carry into this public repo:
# identity, credentials and signing, per-host URL rewrites and HTTP settings
# (tokens in extraheader), and includes (paths, and whatever they pull in).
# git prints section names in lower case (includeIf -> includeif).
GIT_CONFIG_PRIVATE_KEYS='^(user|credential|url|http|gpg|include|includeif|sendemail|github|lfs|remote)\.|^core\.sshcommand$'

# git_config_private_keys FILE: prints the keys of FILE that match
# GIT_CONFIG_PRIVATE_KEYS, one per line (names only, never values); fails
# when git cannot read FILE.
git_config_private_keys() {
    local keys
    keys="$(git config --file "$1" --no-includes --name-only --list)" || return 1
    grep -E "$GIT_CONFIG_PRIVATE_KEYS" <<< "$keys" | sort -u
    return 0
}

# pull_git_config SRC DEST: copies the host's shared git config into the
# repo, unless it holds a private key (see above) or cannot be read; then it
# is left out, the keys are named with how to move them, and the rest of the
# sync goes on (the run ends non-zero).
pull_git_config() {
    local src="$1" dest="$2" keys key
    if ! keys="$(git_config_private_keys "$src" 2>/dev/null)"; then
        echo ""
        echo "⚠️  Not copying $src: git cannot read it"
        FAILURES=$((FAILURES + 1))
        return
    fi
    if [[ -n "$keys" ]]; then
        echo ""
        echo "⚠️  Not copying $src into the repo (it is public): it has these per-machine keys:"
        while IFS= read -r key; do echo "     $key"; done <<< "$keys"
        echo "   Move them to ~/.gitconfig, which git reads as well and this sync never copies:"
        echo "   copy each entry over (git config --file ~/.gitconfig <key> <value>), then remove"
        echo "   it here (git config --file $src --unset-all <key>), and run this script again."
        FAILURES=$((FAILURES + 1))
        return
    fi
    sync_file "$src" "$dest"
}

# Everything below actually performs the sync, wrapped in main() so this
# file can also be sourced (e.g. by scripts/tests/) to reuse the functions
# above — backup_opts_for, manual_backup_if_openrsync, sync_file,
# detect_win_userprofile — without triggering a real sync as a side effect
# of sourcing it.
main() {

load_sync_settings

confirm_sync "in the repo" "in \$HOME"

echo "🔄 Syncing configurations from HOME to repository..."
echo "Repository: $REPO_DIR"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# Sync .config directories
for dir in "${TARGET_DIRS[@]}"; do
    sync_skipped "$dir" && continue
    exclude="$(target_dir_exclude "$dir")"
    sync_file "$HOME/.config/$dir" "$REPO_DIR/.config/$dir" ${exclude:+"$exclude"}
done

# Sync individual files
sync_skipped zshrc || sync_file "$HOME/.zshrc" "$REPO_DIR/.zshrc"
sync_skipped tmux || sync_file "$HOME/.tmux.conf" "$REPO_DIR/.tmux.conf"
is_sync_skipped starship || sync_file "$HOME/.config/starship.toml" "$REPO_DIR/.config/starship.toml"
# Optional: absent until sync_to_host.sh has run once (or on a host that keeps
# all git config in ~/.gitconfig), which is not a failure. Each part on its
# own, so a host without the hooks never empties the repo's copy.
if ! sync_skipped git; then
    [[ -f "$HOME/.config/git/config" ]] && pull_git_config "$HOME/.config/git/config" "$REPO_DIR/.config/git/config"
    [[ -f "$HOME/.config/git/ignore" ]] && sync_file "$HOME/.config/git/ignore" "$REPO_DIR/.config/git/ignore"
    [[ -d "$HOME/.config/git/hooks" ]] && sync_file "$HOME/.config/git/hooks" "$REPO_DIR/.config/git/hooks"
fi
sync_skipped claude || pull_claude_config

# Sync alacritty. Only alacritty.toml: font.toml next to it is a copy of a
# preset in alacritty/fonts/ that sync_to_host.sh writes, so edit the preset.
if sync_skipped alacritty; then
    :
elif $IS_WSL; then
    # The Windows-native file is base + alacritty-wsl.toml concatenated by
    # sync_to_host.sh; split the fragment back off before writing the repo's
    # base file (see pull_windows_alacritty).
    WIN_USERPROFILE="$(detect_win_userprofile)"
    if [[ -n "$WIN_USERPROFILE" && -d "$WIN_USERPROFILE" ]]; then
        # The fragment as sync_to_host.sh wrote it, with the user filled in.
        rendered_frag="$(mktemp)"
        if [[ -f "$REPO_DIR/alacritty/alacritty-wsl.toml" ]]; then
            render_wsl_alacritty_fragment "$REPO_DIR/alacritty/alacritty-wsl.toml" "$rendered_frag"
        else
            rm -f "$rendered_frag"   # pull_windows_alacritty reports it missing
        fi
        pull_windows_alacritty \
            "$WIN_USERPROFILE/AppData/Roaming/alacritty/alacritty.toml" \
            "$REPO_DIR/alacritty/alacritty.toml" \
            "$rendered_frag"
        rm -f "$rendered_frag"
    else
        echo ""
        echo "⚠️  Could not detect Windows user profile (needs cmd.exe/wslpath interop)."
        echo "   Skipping Windows-native Alacritty sync."
        FAILURES=$((FAILURES + 1))
    fi
else
    # Native Linux/macOS: Alacritty reads its config from the XDG path.
    if [[ -f "$HOME/.config/alacritty/alacritty.toml" ]]; then
        sync_file "$HOME/.config/alacritty/alacritty.toml" "$REPO_DIR/alacritty/alacritty.toml"
    fi
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if $DRY_RUN; then
    echo "✅ Dry run complete. Run without --dry-run to apply changes."
elif [[ "$FAILURES" -eq 0 ]]; then
    echo "✅ Sync complete!"
    # An `if`, not `[[ ]] && echo`: as main()'s last command, a false test
    # would make a fully successful run (nothing to back up) exit 1.
    if [[ -d "$BACKUP_ROOT" ]]; then echo "   Anything deleted/overwritten was backed up to: $BACKUP_ROOT"; fi
else
    echo "⚠️  Sync finished with $FAILURES failed/skipped step(s) — see warnings above."
    [[ -d "$BACKUP_ROOT" ]] && echo "   Anything deleted/overwritten was backed up to: $BACKUP_ROOT"
    exit 1
fi

}

# Only run main() when executed directly, not when sourced for tests.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
