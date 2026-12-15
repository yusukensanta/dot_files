#!/usr/bin/env zsh
# ~/.config/zsh/00-env.zsh
# Environment variables and PATH configuration

# === OS DETECTION ===
# $OSTYPE is a zsh builtin parameter (already set before any config file
# runs), so this costs nothing — no `uname` fork needed. Prefer
# `command -v`/`[[ -f ]]` checks over branching on this wherever the
# capability check alone is enough (clipboard tools, file-manager opener,
# below): that keeps working correctly even in cases $DOTFILES_OS can't
# anticipate (WSL with an X11 clipboard bridge installed, a Linux box with
# BSD-style tools, etc). Reach for $DOTFILES_OS only where the two OSes
# genuinely disagree on syntax/behavior for the same tool — see
# 04-fzf-tab.zsh's ls fallback for a concrete example (BSD ls's color flag
# isn't GNU ls's).
case $OSTYPE in
    darwin*) typeset -g DOTFILES_OS=macos ;;
    linux*)  typeset -g DOTFILES_OS=linux ;;
    *)       typeset -g DOTFILES_OS=other ;;
esac

# === INITIAL SETUP ===
# Land fresh terminal windows in $HOME. Gated on SHLVL (only the outermost
# shell, not a nested one) so this doesn't fight `cd ~/project && zsh`, a
# terminal's "open here", or an editor's :terminal — those spawn a nested
# zsh (SHLVL > 1) that should stay put. tmux panes are also left alone,
# since their cwd is deliberately inherited/set by tmux.
if [[ "$SHLVL" -eq 1 && -z "$TMUX" && "$PWD" != "$HOME" ]]; then
    cd "$HOME"
fi

# === PATH MANAGEMENT ===
# Ensure unique PATH entries
typeset -U PATH

# Existence-gated: an unconditional entry for a tool not installed on this
# machine just pollutes $PATH (and costs every external-command lookup a
# useless stat down the line) for no benefit — same OS on two machines can
# easily have a different subset of these actually installed.
#
# scripts/install_zsh_tools.sh looks commands up in the same order (Homebrew,
# ~/.cargo/bin, ~/.local/bin, the rest) so that the versions it checks are
# those of the binaries this shell runs. Change the order or the Homebrew
# prefixes here and there together; the tests compare them.
[[ -d "$HOME/.local/bin" ]] && export PATH="$HOME/.local/bin:$PATH"
[[ -d "$HOME/.cargo/bin" ]] && export PATH="$HOME/.cargo/bin:$PATH"
[[ -d "$HOME/.google-cloud-sdk/bin" ]] && export PATH="$HOME/.google-cloud-sdk/bin:$PATH"

# Homebrew on macOS: check its two prefixes directly (fast, no subprocess),
# Apple Silicon first, then Intel. Check for the `brew` binary itself, not
# just the bin dir: /usr/local/bin exists on machines without Homebrew too
# (stock Linux, Apple Silicon Macs).
# Homebrew on Linux (/home/linuxbrew/.linuxbrew) is deliberately not in the
# list. Its packages pull in their own copies of basic tools (clear, column,
# getopt, bzip2, ...), and at the front of PATH those replace the distro's.
# Someone who does want it there adds it in their own shell profile.
typeset -ga DOTFILES_BREW_PREFIXES=(/opt/homebrew /usr/local)
for brew_prefix in "${DOTFILES_BREW_PREFIXES[@]}"; do
    if [[ -x "$brew_prefix/bin/brew" ]]; then
        export PATH="$brew_prefix/bin:$PATH"
        break
    fi
done

# Package managers' global bin directories (coursier, dotnet tools, pnpm;
# bun in .zshrc) go at the END, after the system directories: anything a
# package installs there is then found only when nothing earlier has the
# same name, so a package can't shadow ls, git or sudo. ~/.local/bin and
# ~/.cargo/bin above keep their place in front (their tools are meant to
# win over the distro's). typeset -U keeps the first copy of a duplicate.
[[ -d "$HOME/.local/share/coursier/bin" ]] && path+=("$HOME/.local/share/coursier/bin")
[[ -d "$HOME/.dotnet" ]] && path+=("$HOME/.dotnet")
export AWS_PAGER=""

export PNPM_HOME="$HOME/.local/share/pnpm"
[[ -d "$PNPM_HOME" ]] && path+=("$PNPM_HOME")

# === SECURITY SETTINGS ===
umask 022

# === CACHED SUBPROCESS INIT SCRIPTS ===
# sheldon/starship/fzf's `init`/`source` subcommands regenerate an
# identical script every single shell start (same plugins.lock, same
# binary -> same output) purely to fork+exec that binary. Cache the
# output and only pay the fork again when the thing that determines the
# output actually changed. Shared here (not in 02-plugins.zsh/40-tools.zsh,
# which use it) since 00-env.zsh is guaranteed to load first.
# NEVER read $commands / $+commands[...] / ${commands[...]} at startup: the
# first access makes zsh hash every executable on $PATH, and under WSL that
# includes the Windows directories (/mnt/c/WINDOWS/system32 alone is ~5000
# files behind a 9p mount) — measured 61-65ms, vs 0.1ms for `command -v`,
# which stops at the first PATH hit. The gate arguments below are therefore
# built with $(command -v tool) (a tiny fork, only after the caller has
# checked the tool exists — a *missing* tool makes `command -v` scan the
# whole PATH too). scripts/tests/test_zsh_startup.sh fails on any use.
_dotfiles_cached_source() {
    local cache=$1 gate=$2
    shift 2
    if [[ ! -s "$cache" || "$gate" -nt "$cache" ]]; then
        mkdir -p "${cache:h}"
        local tmp="${cache}.tmp.$$"
        if "$@" >| "$tmp"; then
            mv -f "$tmp" "$cache"
        else
            rm -f "$tmp"
            return 1
        fi
    fi
    source "$cache"
}
