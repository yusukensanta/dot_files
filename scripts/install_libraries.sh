#!/usr/bin/env bash
# Install the rest of the toolchain, after install_zsh_tools.sh: base
# packages (tmux, neovim, ...), mise with several language
# runtimes, the fonts of the Alacritty presets, tpm, Docker, a few cargo
# tools, and Neovim's plugins. Uses
# Homebrew on macOS and apt (with sudo) on Debian/Ubuntu.
#
# Each step can be left out on one machine, e.g. a work machine where Docker
# or globally installed language runtimes are not wanted, from the untracked
# machine-local settings file (scripts/lib/local_settings.sh):
#   LIBRARIES_SKIP="docker mise"            steps not to run
#   LIBRARIES_MISE_RUNTIMES="node python"   what mise installs (empty: none)
# Step names: packages macos fonts mise tpm docker cargo neovim. A value given in
# the environment wins over the file; an unknown step name stops the run
# before anything is installed.
#
# A step that fails is reported and the remaining steps still run; the
# failed steps are listed at the end and the exit status is then non-zero.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/platform.sh
source "$SCRIPT_DIR/lib/platform.sh"
# shellcheck source=lib/local_settings.sh
source "$SCRIPT_DIR/lib/local_settings.sh"
# shellcheck source=lib/pins.sh
source "$SCRIPT_DIR/lib/pins.sh"
# shellcheck source=lib/release.sh
source "$SCRIPT_DIR/lib/release.sh"

have() { command -v "$1" &>/dev/null; }

LIBRARIES_STEPS="packages macos fonts mise tpm docker cargo neovim"
# coursier: nvim-metals installs and updates Metals (the Scala language
# server) with it.
# yq is the Go one (mikefarah) from mise: Debian/Ubuntu's apt `yq` is the
# unrelated Python jq wrapper, so apt must not provide it.
# actionlint (and shellcheck from the packages step) are what the Claude Code
# lint_on_edit hook runs; apt has no actionlint, so mise provides it everywhere.
DEFAULT_MISE_RUNTIMES="go java node python ruby rust terraform sbt coursier poetry yq actionlint"
# win32yank is a Windows executable fetched outside any package manager, so
# the release is pinned and its archive checked. To bump it, change both.
WIN32YANK_VERSION=v0.1.1
WIN32YANK_SHA256=247c9a05b94387a884b49d3db13f806b1677dfc38020f955f719be6902260cd6
# The font archives outside Homebrew are pinned the same way (the versions
# match Homebrew's font-fira-code-nerd-font and font-moralerspace-hw casks).
FIRACODE_URL=https://github.com/ryanoasis/nerd-fonts/releases/download/v3.5.1/FiraCode.tar.xz
FIRACODE_SHA256=68e3bd6164864b8b514605bc34e3a87ac401c8c48682fcce6478c70263340207
MORALERSPACE_URL=https://github.com/yuru7/moralerspace/releases/download/v2.0.0/MoralerspaceHW_v2.0.0.zip
MORALERSPACE_SHA256=500a7774297c829265ebd472b6d8c1159cfb3e9daa4ca0570170af541b991b7d

# === SYSTEM PACKAGES ===

# Homebrew lives in /opt/homebrew (Apple silicon) or /usr/local (Intel) and
# is on PATH only once its shellenv has been evaluated. Every step runs in a
# subshell, so a brew installed by one step is not on PATH for the next
# unless main() calls use_homebrew in between. HOMEBREW_PREFIXES overrides the
# list (the tests point it at a fake prefix).
load_homebrew_env() {
  have brew && return 0
  local prefix
  for prefix in ${HOMEBREW_PREFIXES-/opt/homebrew /usr/local}; do
    if [[ -x "$prefix/bin/brew" ]]; then
      eval "$("$prefix/bin/brew" shellenv)"
      return 0
    fi
  done
  return 1
}

# Installs Homebrew with its official installer when it is not there yet
# (that asks for sudo and installs Xcode's command line tools itself).
install_homebrew() {
  load_homebrew_env && return 0
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  load_homebrew_env
}

use_homebrew() {
  [[ "$OS" == Darwin ]] || return 0
  load_homebrew_env || true
}

install_packages_darwin() {
  install_homebrew
  brew install curl unzip git zsh fzf fd bat ripgrep tmux jq sqlite3 eza zoxide btop neovim shellcheck
}

# Debian/Ubuntu install fd and bat under collision-avoiding names
# (`fdfind`/`batcat`) instead of `fd`/`bat`, so nothing that expects the
# upstream binary name finds them. Symlink into ~/.local/bin, already on
# PATH (00-env.zsh), without clobbering a real fd/bat if one's already
# there from elsewhere (e.g. cargo install).
link_renamed_debian_binaries() {
  mkdir -p "$HOME/.local/bin"
  if [[ ! -x "$HOME/.local/bin/fd" ]] && have fdfind; then
    ln -sf "$(command -v fdfind)" "$HOME/.local/bin/fd"
  fi
  if [[ ! -x "$HOME/.local/bin/bat" ]] && have batcat; then
    ln -sf "$(command -v batcat)" "$HOME/.local/bin/bat"
  fi
}

# WSL clipboard: win32yank.exe, not xclip/xsel — those need an X
# server WSL doesn't have; win32yank works headless. .tmux.conf
# already uses it; Neovim's WSL clipboard provider (options.lua) does
# too. xclip stays installed regardless — 20-keybindings.zsh's
# copy-command widget still uses it on non-WSL Linux with X11.
install_win32yank() {
  $IS_WSL && ! have win32yank.exe || return 0
  local work zip got status=0
  work="$(mktemp -d)"
  zip="$work/win32yank.zip"
  if curl -fsSL -o "$zip" \
      "https://github.com/equalsraf/win32yank/releases/download/${WIN32YANK_VERSION}/win32yank-x64.zip"; then
    got="$(sha256_of "$zip")"
    if [[ "$got" == "$WIN32YANK_SHA256" ]]; then
      mkdir -p "$HOME/.local/bin"
      unzip -p "$zip" win32yank.exe > "$HOME/.local/bin/win32yank.exe"
      chmod +x "$HOME/.local/bin/win32yank.exe"
    else
      echo "error: win32yank checksum mismatch (expected $WIN32YANK_SHA256, got $got); not installed" >&2
      status=1
    fi
  else
    echo "warning: could not download win32yank.exe — WSL clipboard integration will not work" >&2
  fi
  rm -rf "$work"
  return "$status"
}

install_packages_linux() {
  sudo apt-get update
  sudo apt-get install -y \
    curl \
    unzip \
    git \
    zsh \
    fzf \
    fd-find \
    bat \
    ripgrep \
    tmux \
    jq \
    sqlite3 \
    xclip \
    neovim \
    shellcheck \
    software-properties-common

  # Its own call: btop is missing from Debian 11 and Ubuntu 20.04, and one
  # unknown package would fail the whole install above.
  sudo apt-get install -y btop || echo "warning: btop is not available from apt here; skipped" >&2

  link_renamed_debian_binaries
  install_win32yank
}

install_system_packages() {
  case "$OS" in
    Darwin) install_packages_darwin ;;
    Linux) install_packages_linux ;;
  esac
}

# === MACOS ===

# macOS-only extras (the WSL-only counterpart is win32yank above); a no-op
# elsewhere. GNU coreutils, sed, grep and findutils come g-prefixed (gsed,
# ggrep, ...): nothing here puts their unprefixed "gnubin" dirs on PATH, so
# macOS's own tools keep winning in scripts, and the GNU ones are there on
# demand. Alacritty is a cask; one that was dragged into /Applications by
# hand is left alone. Its fonts are the fonts step's.
install_macos_extras() {
  [[ "$OS" == Darwin ]] || return 0
  install_homebrew
  brew install coreutils gnu-sed grep findutils
  if ! have alacritty && [[ ! -d /Applications/Alacritty.app ]]; then
    brew install --cask alacritty
  fi
}

# === FONTS ===

# The fonts of both Alacritty presets (alacritty/fonts/), so ALACRITTY_FONT
# can name either, installed for the current user wherever Alacritty runs:
# macOS (the macos step installs it), native Linux with alacritty on PATH,
# and WSL with the Windows alacritty.exe on PATH (Alacritty is a Windows
# program there, so the fonts go to Windows). A font already installed, from
# here or by hand, is left alone; only a missing one is downloaded.
# FONTS_DIRS (colon-separated, the first the one installed into) overrides
# where fonts are looked for, which the tests use.
#
# font_files PRESET: the font files of that preset, the first the Regular.
font_files() {
  case "$1" in
    firacode) echo "FiraCodeNerdFont-Regular.ttf FiraCodeNerdFont-Bold.ttf FiraCodeNerdFont-Light.ttf FiraCodeNerdFont-Medium.ttf FiraCodeNerdFont-Retina.ttf FiraCodeNerdFont-SemiBold.ttf" ;;
    moralerspace) echo "MoralerspaceNeonHW-Regular.ttf MoralerspaceNeonHW-Bold.ttf MoralerspaceNeonHW-Italic.ttf MoralerspaceNeonHW-BoldItalic.ttf" ;;
  esac
}

# font_dirs: where installed fonts are looked for, one per line (a Windows
# profile path may have spaces), the first the one this script installs into.
font_dirs() {
  if [[ -n "${FONTS_DIRS:-}" ]]; then
    tr ':' '\n' <<< "$FONTS_DIRS"
  elif [[ "$OS" == Darwin ]]; then
    printf '%s\n' "$HOME/Library/Fonts" /Library/Fonts
  elif $IS_WSL; then
    local profile windir
    profile="$(win_env_path USERPROFILE)"
    windir="$(win_env_path WINDIR)"
    printf '%s\n' "$profile/AppData/Local/Microsoft/Windows/Fonts" "$windir/Fonts"
  else
    printf '%s\n' "${XDG_DATA_HOME:-$HOME/.local/share}/fonts" /usr/share/fonts /usr/local/share/fonts
  fi
}

# font_installed FILE: true when FILE is in one of font_dirs (recursively:
# Linux font dirs have subdirectories).
font_installed() {
  local dir
  while IFS= read -r dir; do
    [[ -d "$dir" ]] && [[ -n "$(find "$dir" -name "$1" -print -quit 2>/dev/null)" ]] && return 0
  done < <(font_dirs)
  return 1
}

# install_font_archive PRESET URL SHA256 DEST: downloads the pinned archive,
# checks it, and puts the preset's font files into DEST.
install_font_archive() {
  local preset="$1" url="$2" want="$3" dest="$4" work archive got file
  local -a members=()
  work="$(mktemp -d)"
  archive="$work/${url##*/}"
  if ! curl -fsSL -o "$archive" "$url"; then
    echo "error: could not download $url" >&2
    rm -rf "$work"; return 1
  fi
  got="$(sha256_of "$archive")"
  if [[ "$got" != "$want" ]]; then
    echo "error: $preset font checksum mismatch (expected $want, got $got); not installed" >&2
    rm -rf "$work"; return 1
  fi
  mkdir -p "$work/x" "$dest"
  # Only the preset's files: the Moralerspace zip holds five families. The
  # tar archive is unpacked whole: member wildcards need GNU tar's
  # --wildcards, which bsdtar (macOS, some Linux) rejects.
  for file in $(font_files "$preset"); do members+=("*$file"); done
  case "$archive" in
    *.tar.xz) tar -xJf "$archive" -C "$work/x" ;;
    *.zip) unzip -q -o "$archive" "${members[@]}" -d "$work/x" ;;
  esac
  for file in $(font_files "$preset"); do
    got="$(find "$work/x" -name "$file" -print -quit)"
    if [[ -z "$got" ]]; then
      echo "error: $file not in $url" >&2
      rm -rf "$work"; return 1
    fi
    cp "$got" "$dest/$file"
    $IS_WSL && register_windows_font "$dest/$file"
  done
  rm -rf "$work"
}

# register_windows_font FILE: a font copied into the per-user font folder
# is only loaded by Windows once it has its value under HKCU.
register_windows_font() {
  reg.exe add 'HKCU\Software\Microsoft\Windows NT\CurrentVersion\Fonts' \
    /v "$(basename "$1" .ttf) (TrueType)" /t REG_SZ /d "$(wslpath -w "$1")" /f >/dev/null
}

install_fonts() {
  case "$OS" in
    Darwin) ;;
    *) if $IS_WSL; then have alacritty.exe || return 0; else have alacritty || return 0; fi ;;
  esac
  local preset url sha cask dest
  dest="$(font_dirs | head -n 1)"
  if [[ -z "$dest" || "$dest" == /AppData/* ]]; then
    echo "error: could not find the font folder (under WSL: needs cmd.exe/wslpath interop)" >&2
    return 1
  fi
  for preset in firacode moralerspace; do
    if font_installed "$(font_files "$preset" | cut -d' ' -f1)"; then
      echo "   $preset font already installed"
      continue
    fi
    case "$preset" in
      firacode) url="$FIRACODE_URL" sha="$FIRACODE_SHA256" cask=font-fira-code-nerd-font ;;
      moralerspace) url="$MORALERSPACE_URL" sha="$MORALERSPACE_SHA256" cask=font-moralerspace-hw ;;
    esac
    if [[ "$OS" == Darwin ]]; then
      brew install --cask "$cask"
    else
      install_font_archive "$preset" "$url" "$sha" "$dest"
    fi
  done
  if [[ "$OS" == Linux ]] && ! $IS_WSL && have fc-cache; then fc-cache -f "$dest"; fi
  if $IS_WSL; then
    echo "   restart Alacritty to pick up a newly installed font; if it still shows another font, sign out of Windows and back in"
  else
    echo "   restart Alacritty to pick up a newly installed font"
  fi
}

# === MISE ===

# mise replaces asdf: single Rust binary, no shim-per-invocation
# overhead, and its registry resolves common tools automatically without
# a separate "plugin add" step. Homebrew on macOS; on Linux the pinned
# release (MISE_VERSION and its checksums in lib/pins.sh) into
# ~/.local/bin, checked against its sha256, instead of mise.run's script.
install_mise_release() {
  local platform os
  if ! platform="$(release_platform)"; then
    echo "error: no mise release for $(uname -s) $(uname -m)" >&2
    return 1
  fi
  # mise names its assets linux-x64-musl / macos-arm64, ...
  case "$platform" in
    linux_*) os="linux-${platform#linux_}-musl" ;;
    darwin_*) os="macos-${platform#darwin_}" ;;
  esac
  install_release_binary mise \
    "https://github.com/jdx/mise/releases/download/v${MISE_VERSION}/mise-v${MISE_VERSION}-${os}.tar.gz" \
    "$(mise_sha256_for "$platform")" mise/bin/mise
}

install_mise_and_runtimes() {
  if ! have mise; then
    case "$OS" in
      Darwin) brew install mise ;;
      Linux) install_mise_release ;;
    esac
  fi

  # A fresh install puts mise in ~/.local/bin.
  export PATH="$HOME/.local/bin:$PATH"

  # Unset: the default list. Set but empty: no runtimes at all.
  local runtime runtimes="${LIBRARIES_MISE_RUNTIMES-$DEFAULT_MISE_RUNTIMES}"
  for runtime in $runtimes; do
    mise use --global "${runtime}@latest"
  done

  if in_list rust "$runtimes"; then
    # mise sets RUSTUP_TOOLCHAIN, which rustup ranks above a project's
    # rust-toolchain.toml; reading that file makes the project's pin win.
    mise settings add idiomatic_version_file_enable_tools rust
    # Editors run the toolchain's own rust-analyzer (see nvim's
    # lua/plugins/lang/rust.lua); rust-src lets it resolve std. A project pinned to
    # another toolchain needs the same command run once inside it.
    mise exec -- rustup component add rust-analyzer rust-src
  fi
}

# Each step runs in a subshell (see run_step), so PATH changes made inside
# the mise step are gone afterwards. Put mise and its tools (cargo from its
# rust, pip from its python) on PATH here, for the steps that follow.
use_mise_tools() {
  export PATH="$HOME/.local/bin:$PATH"
  have mise || return 0
  local mise_env
  if mise_env="$(mise env -s bash)"; then
    eval "$mise_env"
  else
    echo "⚠️  could not read mise's environment: later steps may not find cargo/pip" >&2
  fi
}

# === TMUX ===

# clone_at_commit REPO DIR COMMIT: clones github.com/REPO into DIR and checks
# out COMMIT; a checkout that fails is removed so a re-run tries again. An
# existing DIR is left alone.
clone_at_commit() {
  local repo="$1" dir="$2" commit="$3"
  [[ -d "$dir" ]] && return 0
  git clone --quiet "https://github.com/$repo" "$dir"
  if ! git -C "$dir" -c advice.detachedHead=false checkout --quiet "$commit"; then
    rm -rf "$dir"
    echo "error: $repo has no commit $commit; not installed" >&2
    return 1
  fi
}

# tmux plugin manager — .tmux.conf's `run '~/.tmux/plugins/tpm/tpm'` (at
# the bottom of the file, initializing every @plugin declared above it)
# is a no-op with nothing to run until this exists. Checked out at
# TPM_COMMIT (lib/pins.sh), not whatever master is today.
# tmux-continuum is installed here too, at CONTINUUM_COMMIT: its @plugin line
# can't pin a commit (TPM hands '#ref' to git clone -b), and TPM skips a
# plugin whose directory already exists.
install_tpm() {
  local plugins="$HOME/.tmux/plugins" status=0
  clone_at_commit tmux-plugins/tpm "$plugins/tpm" "$TPM_COMMIT" || status=1
  clone_at_commit tmux-plugins/tmux-continuum "$plugins/tmux-continuum" "$CONTINUUM_COMMIT" || status=1
  return "$status"
}

# === DOCKER ===

install_docker_darwin() {
  brew install --cask docker
  echo "Docker Desktop installed. Launch it once from Applications to finish setup."
}

# Docker's apt signing key (https://docs.docker.com/engine/install/ubuntu/).
# The downloaded key is written to the keyring only when it is this one.
DOCKER_GPG_FINGERPRINT=9DC858229FC7DD38854AE2D88D81803C0EBFCD88

# is_interactive: true when stdin is a terminal someone can answer on.
is_interactive() { [[ -t 0 ]]; }

# confirm_or_print WHAT CMD...: runs CMD only after a "y" on a terminal. Not
# interactive (piped, CI, </dev/null) or any other answer: CMD is not run,
# and printed so it can be run by hand. Always returns 0.
confirm_or_print() {
  local what="$1" answer=""
  shift
  if is_interactive; then
    printf '%s\n  %s\nRun it now? [y/N] ' "$what" "$*"
    read -r answer || answer=""
  else
    echo "$what"
    echo "  Not interactive, so skipped. To do it, run by hand: $*"
    return 0
  fi
  case "$answer" in
    y | Y | yes | YES) "$@" ;;
    *) echo "  Skipped. To do it later, run: $*" ;;
  esac
}

# docker_key_fingerprint FILE: prints the fingerprint of the one primary key
# in FILE (armored or not); fails when FILE holds no key or more than one.
docker_key_fingerprint() {
  local type fpr primaries=0 want_fpr=false found=""
  # Field 10 of a with-colons "fpr" record is the fingerprint.
  while IFS=: read -r type _ _ _ _ _ _ _ _ fpr _; do
    case "$type" in
      pub) primaries=$((primaries + 1)); want_fpr=true ;;
      sub) want_fpr=false ;;
      fpr) if $want_fpr; then found="$fpr"; want_fpr=false; fi ;;
    esac
  done < <(gpg --batch --with-colons --show-keys "$1" 2>/dev/null)
  [[ "$primaries" -eq 1 && -n "$found" ]] || return 1
  echo "$found"
}

# Note for a work machine: this can add you to the `docker` group, which is
# as good as root on this machine; Docker Desktop (macOS) has license terms
# for use at a company. LIBRARIES_SKIP=docker leaves the step out.
install_docker_linux() {
  # Only runs when docker isn't already installed (see install_docker) —
  # `apt-get remove containerd runc` would otherwise cascade into removing
  # an already-installed docker-ce on a re-run. Removing packages another
  # tool may rely on is asked first.
  confirm_or_print "Docker's packages conflict with the distro's docker/containerd/runc; remove those:" \
    sudo apt-get remove -y docker docker-engine docker.io containerd runc
  sudo apt-get update
  sudo apt-get install -y apt-transport-https ca-certificates curl software-properties-common
  # $ID (ubuntu/debian) from /etc/os-release: Docker publishes separate
  # apt repos per distro, not just per codename.
  # shellcheck disable=SC1091
  if [[ -r /etc/os-release ]]; then . /etc/os-release; fi
  local docker_repo_os="${ID:-ubuntu}" key fpr
  key="$(mktemp)"
  if ! curl --proto '=https' -fsSL -o "$key" "https://download.docker.com/linux/${docker_repo_os}/gpg"; then
    rm -f "$key"
    echo "error: could not download Docker's apt key" >&2
    return 1
  fi
  fpr="$(docker_key_fingerprint "$key")" || fpr=""
  if [[ "$fpr" != "$DOCKER_GPG_FINGERPRINT" ]]; then
    rm -f "$key"
    echo "error: Docker's apt key has fingerprint '${fpr:-none}', expected $DOCKER_GPG_FINGERPRINT; not adding the repository" >&2
    return 1
  fi
  sudo gpg --batch --yes --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg < "$key"
  rm -f "$key"
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/${docker_repo_os} $(lsb_release -cs) stable" | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null
  sudo apt-get update
  apt-cache policy docker-ce

  sudo apt-get install -y docker-ce
  sudo service docker start
  confirm_or_print "Add $USER to the docker group, so docker runs without sudo (this is as good as root on this machine):" \
    sudo usermod -aG docker "$USER"
  echo "Once $USER is in the docker group, log out/in (or run: newgrp docker) for it to take effect."
}

install_docker() {
  have docker && return 0
  case "$OS" in
    Darwin) install_docker_darwin ;;
    Linux) install_docker_linux ;;
  esac
}

# === CARGO TOOLS ===

# crate name vs installed binary name differ for git-delta (normally
# already installed by install_zsh_tools.sh; this covers a release whose
# apt has no git-delta and a machine that had no cargo then). eza/zoxide
# land here too rather than the OS package managers above: eza isn't in
# Ubuntu/Debian's own repos (would need yet another third-party apt
# repo), and this keeps both on one portable, distro-version-independent
# path instead of two.
#
# cargo-nextest is the test runner neotest/rustaceanvim pick up for Rust
# (see .config/nvim/lua/plugins/lang/rust.lua); its binary is cargo-nextest.
# Every crate is built with --locked: the dependency versions its authors
# released and tested (Cargo.lock), not whatever semver allows today.
install_cargo_tools() {
  local tool_crates=(fselect git-delta eza zoxide cargo-nextest hyperfine tokei)
  local tool_bins=(fselect delta eza zoxide cargo-nextest hyperfine tokei)
  local i
  for i in "${!tool_crates[@]}"; do
    have "${tool_bins[$i]}" || cargo install --locked "${tool_crates[$i]}"
  done
}

# === NEOVIM ===

# Neovim's Python host provider (used by any plugin with a
# remote-plugin dependency). `pynvim`, not the old deprecated `neovim`
# PyPI name — installed via mise's python above, so this doesn't hit PEP
# 668's externally-managed-environment guard on distro Python. The
# Ruby/Node providers are NOT installed here on purpose: options.lua sets
# loaded_ruby_provider/loaded_node_provider = 0, so `gem`/`npm install -g
# neovim` would just be dead weight (and the slowest step in this script).
#
# Then the plugins (lazy.nvim, see .config/nvim/lua/config/lazy.lua), at the
# commits in the repo's lazy-lock.json: never `Lazy sync`/`update`, which
# move every plugin past the lockfile and rewrite it.
#
# pynvim is optional (only remote plugins use it), so a missing pip or a
# refused install (distro Python under PEP 668, mise skipped or without
# python) is a warning: it must not stop the plugin restore below, which
# every machine needs.
setup_neovim() {
  if ! have pip; then
    echo "warning: no pip on PATH (mise's python not installed?); pynvim skipped, Neovim's Python provider stays off" >&2
  elif ! pip install pynvim; then
    echo "warning: pip install pynvim failed (distro Python refuses under PEP 668?); Neovim's Python provider stays off" >&2
  fi
  restore_nvim_plugins
}

# Mirrors lazy_restore in sync_to_host.sh (which explains each step): install
# what is missing, put the repo's lockfile in place, restore and clean, and
# put the repo's lockfile back again, as lazy rewrites it after each command.
# The repo's own lazy-lock.json is only read. On a machine whose Neovim
# config is not synced yet (this script runs before sync_to_host.sh) there
# is nothing to install into; Neovim's first start installs the plugins at
# the locked commits once it is.
restore_nvim_plugins() {
  local config="$HOME/.config/nvim" repo_lock="$SCRIPT_DIR/../.config/nvim/lazy-lock.json" status=0
  if [[ ! -f "$config/init.lua" ]]; then
    echo "   no Neovim config in $config yet: run sync_to_host.sh, then start nvim once to install its plugins"
    return 0
  fi
  if (cd "$HOME" && nvim --headless "+Lazy! install" +qa) \
    && cp "$repo_lock" "$config/lazy-lock.json" \
    && (cd "$HOME" && nvim --headless "+Lazy! restore" "+Lazy! clean" \
      "+lua if require('lazy.manage.checker').has_errors() then vim.cmd('cquit 1') end" +qa); then
    echo "   Neovim plugins match lazy-lock.json"
  else
    echo "error: Neovim plugin restore failed; run :Lazy to see which plugin" >&2
    status=1
  fi
  cp "$repo_lock" "$config/lazy-lock.json" || status=1
  return "$status"
}

# === RUNNING THE STEPS ===

FAILED_STEPS=()

# run_step NAME FUNCTION: runs FUNCTION unless NAME is in LIBRARIES_SKIP. A
# failure is recorded and the run carries on. The step runs as a plain
# statement in a subshell with errexit on, not as `FUNCTION || ...`: inside
# a function called from an `||` list bash ignores `set -e`, so a failing
# command would not stop the step and its later commands would still run.
run_step() {
  local name="$1" fn="$2" rc
  if in_list "$name" "${LIBRARIES_SKIP:-}"; then
    echo "⏭️  skipping $name (LIBRARIES_SKIP)"
    return 0
  fi
  echo ""
  echo "==> $name"
  set +e
  (
    set -e
    "$fn"
  )
  rc=$?
  set -e
  if ((rc != 0)); then
    FAILED_STEPS+=("$name (exit $rc)")
    echo "⚠️  step $name failed (exit $rc); carrying on with the rest" >&2
  fi
}

main() {
  case "$OS" in
    Darwin | Linux) ;;
    *)
      echo "Unsupported OS: $OS" >&2
      exit 1
      ;;
  esac
  load_local_settings LIBRARIES_SKIP LIBRARIES_MISE_RUNTIMES
  check_names LIBRARIES_SKIP "${LIBRARIES_SKIP:-}" "$LIBRARIES_STEPS" || exit 1

  use_homebrew
  run_step packages install_system_packages
  use_homebrew
  run_step macos install_macos_extras
  use_homebrew
  run_step fonts install_fonts
  use_homebrew
  run_step mise install_mise_and_runtimes
  use_mise_tools
  run_step tpm install_tpm
  run_step docker install_docker
  run_step cargo install_cargo_tools
  run_step neovim setup_neovim

  echo ""
  if ((${#FAILED_STEPS[@]} > 0)); then
    echo "⚠️  Finished with ${#FAILED_STEPS[@]} failed step(s):" >&2
    local step
    for step in "${FAILED_STEPS[@]}"; do
      echo "   - $step" >&2
    done
    exit 1
  fi
  echo "✅ Libraries installation complete!"
}

# Only run main() when executed, not when sourced by the tests.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
