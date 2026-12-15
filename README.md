# dot_files

<!-- portfolio-badge -->
[![Portfolio Docs](https://img.shields.io/badge/docs-yusukensanta.github.io-blue?style=flat-square)](https://yusukensanta.github.io/projects/dot_files/)
<!-- portfolio-badge -->

[![install and sync scripts](https://github.com/yusukensanta/dot_files/actions/workflows/scripts.yml/badge.svg?branch=master)](https://github.com/yusukensanta/dot_files/actions/workflows/scripts.yml)
[![zsh startup (Linux)](https://github.com/yusukensanta/dot_files/actions/workflows/zsh-linux.yml/badge.svg?branch=master)](https://github.com/yusukensanta/dot_files/actions/workflows/zsh-linux.yml)
[![zsh startup (macOS)](https://github.com/yusukensanta/dot_files/actions/workflows/zsh-macos.yml/badge.svg?branch=master)](https://github.com/yusukensanta/dot_files/actions/workflows/zsh-macos.yml)

Personal dotfiles for zsh, Neovim, tmux, Alacritty, and Starship — shared across WSL, native Linux, and macOS dev machines.

- **Fast shell:** zsh startup went from 90ms to 12ms on average (WSL2, Ubuntu 24.04), and a test guards the rules that keep it there.
- **Tested in CI:** the bootstrap script runs on macOS and on bare Ubuntu 22.04, 24.04 and 26.04 containers; the install and sync scripts have their own test suite and pass shellcheck.
- **Safe syncing:** both sync directions ask first, support `--dry-run`, and back up whatever they would overwrite or delete.
- **Work-machine friendly:** shared files carry no identity; per-machine settings live in untracked local files.
- **Parallel agents:** [`hagent`](https://github.com/yusukensanta/dot_files/blob/master/claude/scripts/hagent.py) runs Claude Code sessions per git worktree and cleans up the finished ones.

## Contents

```
.config/nvim/       Neovim config (lazy.nvim, LSP, DAP, treesitter, etc.)
.config/zsh/        Modular zsh config, loaded in numeric order (00-env, 02-plugins, ...)
.config/zsh/local.d/ Host-specific/private zsh extensions, auto-loaded, untracked (gitignored)
.config/sheldon/     Sheldon zsh plugin manager config
.config/starship/    Starship prompt config (Tokyo Night preset) + AWS/GCloud session segments
.config/git/         Shared, identity-free git settings (delta, pull.rebase, ...), global
                     gitignore for secret files, gitleaks pre-commit/pre-push hooks
.tmux.conf           tmux config
claude/              Claude Code user-scope config: CLAUDE.md, statusline, skills, hagent
.zshrc               zsh entrypoint, sources .config/zsh/*
.zshenv              Block merged into ~/.zshenv (skips Ubuntu's system compinit, stamps the startup timer)
alacritty/           Alacritty terminal config and font presets (synced to the Windows-native path under WSL, ~/.config/alacritty elsewhere)
scripts/             Install and sync helper scripts
```

## Extending zsh config

`.zshrc` auto-loads every `*.zsh` file directly in `.config/zsh/`, sorted by
filename — no edits needed to pick up a new one. Prefix it with a two-digit
number to control load order (`00-env`, `02-plugins`, `20-keybindings`, ...).
Plugins load before completion (`03-completion`) on purpose — see the
comment at the top of `02-plugins.zsh`.

For host-specific or private config (secrets, work-only aliases, machine
overrides) that shouldn't be committed, drop `*.zsh` files into
`.config/zsh/local.d/` instead — it's gitignored and loaded last, after
everything else. `sync_here.sh`/`sync_to_host.sh` skip that directory
entirely, so it's never overwritten or deleted by a sync in either direction.

## Setup on a new machine

```bash
git clone git@github.com:yusukensanta/dot_files.git ~/dot_files
cd ~/dot_files

# 1. Install zsh and everything its config needs to start: fzf, fd, ripgrep,
#    bat, eza, zoxide, starship, sheldon (+ plugins), and delta for git
./scripts/install_zsh_tools.sh

# 2. Install the remaining base packages, language runtimes (mise), and tools
./scripts/install_libraries.sh

# 3. Copy configs from the repo into $HOME
./scripts/sync_to_host.sh
```

`install_zsh_tools.sh` runs first and needs only bash. It installs zsh, git and curl; delta, the pager the shared git config uses (from cargo where apt has none, as on Ubuntu 22.04 and Debian 12); gitleaks, which the global git hooks need (from Homebrew, or else the pinned release checked against its sha256, into `~/.local/bin`); the CLI tools the zsh config uses (fzf, fd, ripgrep, bat, eza, zoxide); and starship and sheldon (plus its plugins). It uses Homebrew on macOS and apt on Debian/Ubuntu. Where apt is used, starship and sheldon come from their pinned release (sheldon from `cargo install --locked` of the pinned version when cargo is there): the asset is checked against its sha256 in `scripts/lib/pins.sh` and goes into `~/.local/bin`, so no sudo is needed and no downloaded script is piped into a shell. Linux does not need Homebrew: one that is installed next to apt is not used, and the zsh config does not put it on `PATH` (on a distro without apt, a Homebrew already on `PATH` is used). Re-running skips anything already installed.

zsh, fzf, sheldon and gitleaks have a minimum version, set in one place: `scripts/lib/min_versions.sh` (each with the reason for it). The script upgrades an older one, first through the package manager and then, for fzf, sheldon and gitleaks, with the pinned, checksum-checked release (cargo for sheldon when there is one) into `~/.local/bin`, so an old distro package is not a blocker and no sudo is needed for that step. The script looks commands up in the same order as the zsh config (Homebrew, `~/.cargo/bin`, `~/.local/bin`, then the rest of `PATH`), so the version it checks is that of the binary zsh will run. An fzf below the minimum has no `fzf --zsh`; the zsh config refuses to half-use it (the fzf key bindings stay off and every new shell says to update).

A step that fails (no sudo rights, a blocked download, a package this distro doesn't have) is a warning, not an abort: the remaining steps still run, the warnings are listed at the end, and the exit status is non-zero only when zsh itself is missing or a tool is still older than its minimum. The zsh config checks each tool with `command -v`, so it starts without the optional ones. Because this runs before `sync_to_host.sh`, sheldon's plugins are installed from the repo's own `plugins.toml` when the machine has none yet.

Per-machine choices for the install and sync scripts go in one untracked file, `~/.config/dot_files/install.local.sh` (see [Using this on a work machine](https://github.com/yusukensanta/dot_files#using-this-on-a-work-machine)).

`install_libraries.sh` supports Ubuntu/Debian (apt) and macOS (Homebrew), installing the rest in steps: `packages` (tmux, neovim, ...), `macos` (GNU tools and Alacritty, macOS only), `fonts` (the fonts of the Alacritty presets, only those missing and only where Alacritty runs, see [alacritty/README.md](alacritty/README.md)), `mise` (with several language runtimes; with Rust it also makes mise follow a project's `rust-toolchain.toml` and adds rust-analyzer + rust-src to the toolchain, see [Neovim: languages](https://github.com/yusukensanta/dot_files#neovim-languages)), `tpm` (tpm and tmux-continuum, at the commits pinned in `scripts/lib/pins.sh`), `docker`, `cargo` (a few Rust tools, built `--locked`) and `neovim` (its plugins, restored to the commits in `lazy-lock.json`, which is left unchanged; nothing to do before `sync_to_host.sh` has put the config in place). On Linux mise is the pinned release, checked against its sha256, in `~/.local/bin`. Homebrew itself is installed with its own upstream installer script, unpinned (accepted risk). A step that fails does not stop the others; the failed steps are listed at the end and the exit status is non-zero.

## Alacritty font

Each machine uses one font preset from `alacritty/fonts/`. `sync_to_host.sh`
copies the chosen preset next to `alacritty.toml` as `font.toml`. Don't edit
`font.toml` by hand: the next sync replaces it.

| Preset | Font | Size | Default on |
|---|---|---|---|
| `moralerspace` | [Moralerspace](https://github.com/yuru7/moralerspace) Neon HW | 11 | Linux, WSL |
| `firacode` | [FiraCode Nerd Font](https://github.com/ryanoasis/nerd-fonts) | 14 | macOS |

**Which one to pick.** If you read or write Japanese, use `moralerspace`: it
draws each Japanese character exactly two columns wide. FiraCode has no
Japanese glyphs, so the OS falls back to another font and the columns may not
line up. Both include the Nerd Font icons that Starship and Neovim use. Alacritty
does not draw ligatures, so FiraCode's ligatures don't show.

**Choose a preset for this machine.** Set `ALACRITTY_FONT` in the untracked
`~/.config/dot_files/install.local.sh`, then sync and restart Alacritty:

```bash
echo 'ALACRITTY_FONT=firacode' >> ~/.config/dot_files/install.local.sh
./scripts/sync_to_host.sh
```

- For one sync only: `ALACRITTY_FONT=firacode ./scripts/sync_to_host.sh`. This
  overrides the file.
- A misspelled name stops the sync before anything is copied.
- `install_libraries.sh` (its `fonts` step) installs the fonts of every preset,
  so you can switch without installing anything first. On Windows, a font that
  was just installed may only load after you sign out and back in.

**Try a font without changing any file.** This applies to the running
Alacritty window only:

```bash
alacritty msg config 'font.normal.family="FiraCode Nerd Font"' 'font.size=14'
alacritty msg config --reset   # back to the config file
```

**Change a preset's size or offset.** Edit `alacritty/fonts/<preset>.toml` and
sync. The change applies to every machine that uses that preset.

**Add a preset.**

1. Create `alacritty/fonts/<name>.toml` with the same keys as the existing
   presets: `[font] size`, `[font.normal] family` and `style`, and optionally
   `[font.offset]`. `family` must be the name the OS knows the font by (Linux:
   `fc-list : family`; Windows and macOS: the font's name in the system font
   settings).
2. Add `<name>` to `ALACRITTY_FONTS` in `scripts/lib/sync_common.sh`.
3. Teach the `fonts` step of `scripts/install_libraries.sh` to install it: the
   font's file names in `font_files`, a pinned release URL and its sha256 next
   to `FIRACODE_URL`, the Homebrew cask, and the name in the `for preset in ...`
   loop.
4. Extend the fonts test in `scripts/tests/test_sync_scripts.sh` and run it.

How `font.toml` is imported and why `alacritty.toml` must not set `[font]` is
explained in [alacritty/README.md](alacritty/README.md).

## zsh startup time

Every new shell prints `✨ ZSH loaded in <N>ms ⚡`: the time from the start of
zsh (stamped in `~/.zshenv`, so system startup files are counted) until the
prompt can be drawn. Work deferred with `zsh-defer` (mise, some
plugins) finishes just after, so it is not in that number.

CI runs the bootstrap script and these checks on macOS and, from a bare
container, on Ubuntu 22.04, 24.04 and 26.04, plus the install/sync scripts'
own test suite and shellcheck (`.github/workflows/`).

Measured on WSL2 Ubuntu 24.04, 90ms -> 12ms average. Two rules keep it there,
and `scripts/tests/test_zsh_startup.sh` fails if either is broken:

- **`~/.zshenv` sets `skip_global_compinit=1`.** Ubuntu's `/etc/zsh/zshrc`
  otherwise runs a full `compinit` before `~/.zshrc` is read;
  `03-completion.zsh` already runs its own cached one.
- **Never read `$commands` / `${commands[x]}` at startup.** The first access
  makes zsh hash every executable on `$PATH`; under WSL that includes
  `/mnt/c/WINDOWS/system32` (~5000 files over 9p) and costs ~60ms. Use
  `command -v x` instead.

`sync_to_host.sh` merges `.zshenv` into `~/.zshenv` as a marked block and
leaves every other line (rustup, employer setup) alone. It is one-way:
`sync_here.sh` does not pull it back.

## Using this on a work machine

Everything shared is identity-free; everything that differs per machine goes
in an untracked local file that the sync scripts never touch.

| What | Shared (tracked) | Per-machine (untracked) |
|------|------------------|-------------------------|
| zsh | `.config/zsh/*.zsh` | `.config/zsh/local.d/*.zsh` |
| abbreviations | `DOTFILES_ABBRS` in `30-abbreviations.zsh` | `DOTFILES_ABBRS[...]=` in a `local.d` file |
| Neovim | `.config/nvim` | `lua/local/init.lua` (e.g. `vim.g.rust_trusted_roots`, where rust-analyzer may start), `lua/local/plugins/*.lua` |
| tmux | `.tmux.conf` | `~/.tmux.conf.local` |
| tool install | `scripts/install_*.sh` | `~/.config/dot_files/install.local.sh` |
| what gets synced | `scripts/sync_*.sh` | `SYNC_SKIP` in the same file |
| git | `.config/git/config`, `ignore`, `hooks/` | `~/.gitconfig` (wins over the shared file) |
| ssh | — | `~/.ssh/config` (never tracked; see below) |
| Claude Code rules | `claude/CLAUDE.md` | `~/.claude/CLAUDE.local.md` (or `SYNC_SKIP="claude-md"`) |
| Claude Code hooks | `claude/hooks/` | registration in `~/.claude/settings.json`, `git-guard.json`, `lint-on-edit.json` |

**Abbreviations.** `gs` + Space (or Enter) becomes `git status` on the
command line; `abbr` lists them all. They are a plain zsh array plus two zle
widgets in `30-abbreviations.zsh`, with no plugin to install. A word expands
only in command position (start of the line, or after `;`, `|`, `&&`, ...),
and a `%` in an expansion is where the cursor lands. To change the list on
one machine, add a `local.d` file:

```zsh
DOTFILES_ABBRS[kx]='kubectx'           # add or replace
unset 'DOTFILES_ABBRS[d]'              # remove
DOTFILES_ABBRS=(gs 'git status -sb')   # or start over with your own
```

**Per-machine plugin overrides.** To drop a plugin on one machine, add a spec to
`~/.config/nvim/lua/local/plugins/work.lua`, e.g.
`return { { "folke/flash.nvim", enabled = false } }` (merged by plugin name).

**Git identity.** `sync_to_host.sh` writes only `~/.config/git/` (`config`,
`ignore`, `hooks/`) and never touches `~/.gitconfig`. Put identity, signing, and credential helpers in
`~/.gitconfig`. `sync_here.sh` refuses to copy a `~/.config/git/config` that has
any `user.`, `credential.`, `url.`, `http.`, `gpg.`, `sendemail.`, `github.`,
`lfs.`, `remote.` or `include`/`includeIf` key, or `core.sshCommand` (it names the keys, never their values, and syncs the rest). To split
work and personal by directory:

```gitconfig
[user]
  name = Your Name
  email = personal@example.com
[includeIf "gitdir:~/work-repos/"]
  path = ~/.gitconfig-work   # user.email, user.signingkey, ...
```

**Secret protection.** The shared config sets `core.hooksPath` to
`~/.config/git/hooks`, so every repo on the machine runs two hooks:
`pre-commit` scans the staged changes with `gitleaks git --pre-commit --staged`,
and `pre-push` scans the commits the push would send (those the remote does not
have yet). A finding blocks the commit or push and is printed with the secret
redacted. The scan uses gitleaks' built-in rules: the scanned repo's own
`.gitleaks.toml` and `.gitleaksignore` are not used (a one-line notice says so)
unless you opt that repo in, and its `.gitattributes` can't mark a file binary
to hide it (git 2.42+); see [Security notes](https://github.com/yusukensanta/dot_files#security-notes). Both then run the
repo's own `.git/hooks/<name>`, and so do all the other hooks git runs through
`core.hooksPath` (`commit-msg`, `post-checkout`, and on a machine that hosts
bare repos `pre-receive` and `update`, ...: symlinks to `_passthrough`),
since a global `core.hooksPath` would otherwise switch off every per-repo hook.
Three are left out on purpose: `push-to-checkout` (its presence replaces git's
own update of a pushed-to worktree), and `reference-transaction` and
`post-index-change` (they run on every ref update and index write); a repo
that needs them can set its own `core.hooksPath`.
A tool that installs hooks (`git lfs install`, say) now
writes them into `~/.config/git/hooks`, which `sync_to_host.sh` replaces: put
those in the repo's `.git/hooks` instead. Without gitleaks both hooks block;
`install_zsh_tools.sh` installs it. A false positive gets a `gitleaks:allow`
comment on the line; `--no-verify` skips every hook once. A repo that sets its own `core.hooksPath` (husky, for
one) replaces the global one and is not scanned, and a `core.hooksPath` in
`~/.gitconfig` wins over the shared one.
`~/.config/git/ignore` (git reads it without being told) keeps common secret
files out of `git add`: `.env*` except `.env.example`, `*.pem`, `*.key`,
`*.p12`, `id_rsa*`, `id_ed25519*`, `credentials.json`, `*.tfstate*`, `.aws/`.

**ssh.** Host entries, IPs, and keys are deliberately not in this repo. Keep
`~/.ssh/config` per machine; to keep work hosts separate, add
`Include ~/.ssh/config.d/*` at the **top** of it and put work hosts in
`~/.ssh/config.d/work`.

**Tool install.** `install_zsh_tools.sh` sources
`~/.config/dot_files/install.local.sh` if it exists (it lives outside the
repo and outside every synced directory, so nothing tracks or overwrites it):

```bash
# tools this machine must not install (curl installer, not allowed here, ...)
ZSH_TOOLS_SKIP="starship eza"

# runs last, for anything only this machine needs
install_local_extras() {
  sudo apt-get install -y some-work-only-tool
}
```

Names for `ZSH_TOOLS_SKIP`: `zsh git curl delta gitleaks fzf fd rg bat eza
zoxide starship sheldon`. A skipped tool is not version-checked either. The file can also set
a different minimum for this machine, e.g. `MIN_VERSION_zsh=5.9`. A value given on the command line
(`ZSH_TOOLS_SKIP="eza" ./scripts/install_zsh_tools.sh`) wins over the file;
`DOTFILES_INSTALL_LOCAL=<path>` points at a different file.

`install_libraries.sh` reads the same file. It needs sudo on Linux, and two
of its steps are worth a thought on a managed machine: `docker` offers to add
you to the `docker` group (as good as root on that machine; asked on a
terminal, only printed otherwise, as is removing the distro's
containerd/runc), checks Docker's apt key fingerprint, and, on macOS, installs
Docker Desktop, whose license terms cover use at a company; `mise` installs
language runtimes globally. To leave steps out or pick the runtimes:

```bash
LIBRARIES_SKIP="docker"                 # steps: packages macos fonts mise tpm docker cargo neovim
LIBRARIES_MISE_RUNTIMES="node python"   # default: go java node python ruby rust terraform sbt coursier poetry yq actionlint
```

**Sync.** `SYNC_SKIP` in the same file keeps things out of both
`sync_to_host.sh` and `sync_here.sh`, e.g. on a work machine whose
`~/.claude/CLAUDE.md` comes from the employer:

```bash
SYNC_SKIP="claude-md"   # names: nvim zsh sheldon starship zshrc zshenv tmux git claude claude-md alacritty
ALACRITTY_FONT="moralerspace"   # Alacritty font preset: moralerspace or firacode (default: firacode on macOS, moralerspace elsewhere)
```

`claude-md` leaves out only `~/.claude/CLAUDE.md`, so the guard hook and the
other Claude Code files are still synced; `claude` leaves out all of them.

As with `ZSH_TOOLS_SKIP`, a value given on the command line wins over the
file. A name that isn't on the list in `LIBRARIES_SKIP` or `SYNC_SKIP` stops
the run before anything is installed or copied, so a typo can't let through
the very thing it was meant to keep out.

**Using this as someone else.** The install and sync scripts read only
`$HOME`/`$USER`, with no hardcoded user or path (the WSL Alacritty config gets
the syncing user filled in). One tracked file is personal:
`claude/CLAUDE.md`, which replaces `~/.claude/CLAUDE.md` (the old one is
backed up). Change it in your fork, or keep it off with
`SYNC_SKIP="claude-md"`.

The abbreviation list is personal too, but needs no fork: override it from
`local.d` (see Abbreviations above).

## Claude Code (user scope)

`claude/` holds the parts of `~/.claude` worth sharing across machines:
`CLAUDE.md`, scripts, skills, the guard hook, `statusline-command.sh`, and
`statusline.json` (just the `statusLine` key of `settings.json`).
`sync_to_host.sh` copies the files and **merges** the key into
`~/.claude/settings.json` with `jq`; everything else in that file (permissions, plugins, model, ...) is left exactly as it is,
and the previous file is backed up first. `sync_here.sh` does the reverse and
only ever reads the `statusLine` key out of `settings.json`. Requires `jq`.

This repo is public: keep anything private (tokens, internal hostnames,
employer details) out of `claude/CLAUDE.md`. Rules for one machine, such as an
employer's, go in `~/.claude/CLAUDE.local.md`: `CLAUDE.md` imports it, the
sync scripts never copy it, and it may be absent. `sync_here.sh` does copy
`~/.claude/CLAUDE.md` into the repo unless `claude-md` is skipped.

### Push and merge guard (`git_guard`)

`claude/CLAUDE.md` lets agents commit, push and open pull requests on their
own. `claude/hooks/git_guard.py` is a Claude Code hook that checks each shell
command first:

| Command | Work repo | Personal repo |
|---|---|---|
| Push to the default branch or a protected one (including force, `--all`, `--mirror`) | denied | asks |
| Other force-push, remote branch delete, tag push, push option that queues a GitLab auto-merge | asks | asks |
| Merging: `gh pr merge` (except in a repo listed in `merge_allowed_repos`), `glab mr merge`, completing an `az repos pr` | asks | asks |
| Deploying or publishing: `gh workflow run`, `gh release create` (or publishing a draft), `glab ci run` / `trigger` / `run-trig`, `glab schedule run`, `glab release create`, `az pipelines run` | asks | asks |
| `gh api` / `glab api` writes that merge, change a branch or its protection, deploy or release; `az repos ref create` / `delete` | asks | asks |
| Other push, commit, pull request creation, rerunning a CI job | allowed as before | allowed as before |

It also asks when it cannot tell what a push would update, for example after a
branch switch in the same command, or when `origin/HEAD` is unset
(`git remote set-head origin -a` fixes that).

A repo is personal only when every push URL belongs to an account listed in
`~/.claude/git-guard.json`; without that file every repo is a work repo. SSH
host aliases count as their own host. `main`, `master` and the remote's default
branch are always guarded; name others a machine deploys from in
`protected_branches` (shell-style patterns):

```json
{
  "personal_accounts": ["github.com/<your-account>"],
  "protected_branches": ["develop", "production", "release/*"],
  "merge_allowed_repos": ["github.com/<your-account>/<repo>"]
}
```

`merge_allowed_repos` lists repos (`host/owner/repo`) where `gh pr merge` runs
without asking, for a repo whose own instructions let the agent merge its pull
requests. It applies only when the guard can tell that the merge goes to a listed
repo: through `--repo`, a pull request URL, or, with neither, every remote of the
current directory, none of them with a `gh-resolved` other than `base`. It is
off when `GH_REPO` or `GH_HOST` appears in the command or the environment, when
an assignment or wrapper (`GIT_DIR=`, `env -C`, `timeout`) precedes `gh`, or when
an earlier part of the command exports, sources or evals anything, runs
`git remote`, `git config` (directly or through an alias) or `gh repo set-default`,
or passes `git` or `gh` a word known only when it runs (`$X`). A `cd` in a
pipeline or in the background makes the directory unknown. Every other row of the
table still applies.

If that file is not valid JSON, has any other key, holds anything but lists of
strings, or names a repo that is not `host/owner/repo`, every push and every merge
asks and every repo counts as work.

Register it in `~/.claude/settings.json`, only after `sync_to_host.sh` has
installed the script: with `"onFailure": "block"` every shell command is
blocked while the hook cannot run. `pyrun` runs it with Python 3.14+ (see
"Python" below):

```json
{"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [
  {"type": "command", "command": "\"$HOME/.claude/scripts/pyrun\" --hook PreToolUse \"$HOME/.claude/hooks/git_guard.py\"",
   "onFailure": "block", "timeout": 30}]}]}}
```

Without `onFailure` (Claude Code 2.1.295 or later), Claude Code lets the command
run when the hook fails: `pyrun` missing, a crash, or the 600-second default
timeout. Only a missing `git_guard.py` blocks either way, as Python then exits 2.
`sync_to_host.sh` warns while the hook is not registered, is registered without
`pyrun`, or without `"onFailure": "block"`.

It reads command text, so it catches mistakes but is not a security boundary: a
push run by another script, piped into a shell, run over SSH or sent with
`curl` is not seen, nor are `gh` and `glab` aliases, `az devops invoke`, or
anything done in a web page. Protect important branches on the server too.

### Python

Every Python file here needs Python 3.14 or newer and says so when started by
an older one. `claude/scripts/pyrun` (synced to `~/.claude/scripts/pyrun`)
finds one, because the first `python3` may be older (macOS ships 3.9 in
`/usr/bin`) and hooks and systemd units do not see an interactive shell's
`PATH`. It tries, in order:

1. `DOTFILES_PYTHON` from the environment, if set (nothing else is tried; set it
   per machine in the hook command or the shell)
2. `python3`, then `python3.NN` on `PATH`, newest first
3. mise's shim (`~/.local/share/mise/shims/python3`) and uv's
   `~/.local/bin/python3.NN`

`install_libraries.sh` installs a current Python with mise (the `python` entry
of `LIBRARIES_MISE_RUNTIMES`); `uv python install 3.14` works as well. With
none found, `pyrun --hook PreToolUse` asks before any `git`, `gh`, `glab` or
`az` command and `--hook PostToolUse` reports the file as not checked, so a
hook never fails open. The hooks keep 3.9-compatible syntax for the same
reason: started directly by an old `python3`, they ask or report instead of
crashing.

### Lint on edit (`lint_on_edit`)

`claude/hooks/lint_on_edit.py` is a Claude Code `PostToolUse` hook. After each
`Write` or `Edit` it lints the file and hands problems back to Claude next to
the tool result:

| File | Linter |
|---|---|
| `*.sh`, `*.bash`, no extension with an `sh`/`bash`/`dash`/`ksh` shebang | `shellcheck`: warnings, errors and SC2086 (unquoted expansion); other info and style findings are left to the repo's own run |
| `*.zsh`, `.zshrc`, `.zshenv`, `.zprofile`, `.zlogin`, `.zlogout`, a `zsh` shebang (also on a `.sh` or `.bash` file) | `zsh -n` |
| `.github/workflows/*.yml` / `*.yaml` | `actionlint` |

The message names the binary that ran, so a wrong one (an unset mise shim, say)
shows. A linter that is not on `PATH` or times out is reported as "not
linted", never as clean. Other files are left alone. `install_libraries.sh`
installs shellcheck (packages step) and actionlint (mise).

Settings, per machine and optional, in `~/.claude/lint-on-edit.json` (never
synced):

```json
{"skip": ["actionlint"], "shellcheck_also": ["SC2046"], "timeout": 30}
```

`skip` turns linters off (`shellcheck`, `zsh`, `actionlint`),
`shellcheck_also` keeps more info or style codes, and `timeout` is seconds per
run (1 to 50, default 30; keep it under the hook's own `timeout` above). Each
repo's `.shellcheckrc` and actionlint config still apply. If the file is
invalid in any way (not a JSON object, another key, a wrong type or value), the
defaults are used and every edit says so. A machine that sets
`LIBRARIES_MISE_RUNTIMES` gets actionlint only if that list names it.

Register it in `~/.claude/settings.json` after `sync_to_host.sh` has installed
the script (until then, every edit reports the missing file):

```json
{"hooks": {"PostToolUse": [{"matcher": "Write|Edit", "hooks": [
  {"type": "command", "command": "\"$HOME/.claude/scripts/pyrun\" --hook PostToolUse \"$HOME/.claude/hooks/lint_on_edit.py\"", "timeout": 60}]}]}}
```

`sync_to_host.sh` warns while the hook is not registered.

### Parallel sessions with herdr (`hagent`)

`claude/scripts/hagent.py` runs Claude Code sessions in
[herdr](https://herdr.dev), one per branch, and removes the git worktrees that
are no longer needed. `sync_to_host.sh` copies it with its skill, links it as
`~/.local/bin/hagent`, and writes herdr's own skill from `herdr --skill`.
Needs Python 3.14+ (see "Python" above), git and, for pull request state, `gh`.

```bash
hagent start feat/x --task "..."   # worktree + herdr workspace + Claude agent
hagent status                      # agents, sessions, last cleanup
hagent clean                       # dry run: SAFE / ASK / KEEP per worktree
hagent clean --apply               # remove the SAFE ones
hagent remove PATH --confirm TOKEN # one ASK item, as printed by `clean`
```

A worktree is a candidate when its pull request is merged or closed, or it has
been inactive for a week. It is `SAFE` only when nothing would be lost (no
uncommitted, untracked or ignored files apart from caches, no commits that only
the worktree's own reflog or refs hold, not locked, not detached) and nothing is
using it. Removing a worktree keeps the branch, except for a merged pull request
whose head equals the branch.

The token for `remove` belongs to one worktree and lapses when its HEAD or a
listed file changes. A worktree with commits that nothing else leads to is
refused until a branch holds them; `clean` prints the command. "In use" is read
from working directories in the Linux process list, so a program that reaches
into a worktree from elsewhere, or a privileged one started outside it, is not
seen.

Settings, per machine and optional, in `~/.claude/hagent.json`:

```json
{
  "roots": ["~/work"],
  "stale_days": 7,
  "cache_names": ["__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", "node_modules"],
  "auto_remove": false
}
```

Setup that the sync does not do for you:

```bash
herdr integration install claude   # lets herdr restore Claude sessions (edits settings.json)
hagent clean                       # check the verdicts first
systemctl --user daemon-reload
systemctl --user enable --now hagent-clean.timer   # Linux/WSL, daily
```

herdr shows no pop-ups by default. For the cleanup notification, add this to
`~/.config/herdr/config.toml` (it also enables herdr's own agent pop-ups;
`"terminal"` and `"system"` are the other choices), then run
`herdr server reload-config`:

```toml
[ui.toast]
delivery = "herdr"
```

The timer only reports until `"auto_remove": true`. It shows a herdr
notification when something was removed, a new item needs approval, or the run
failed; `SAFE` items alone do not notify. Runs are logged in
`~/.local/state/hagent/clean.log`. Removal works on Linux only (it reads
`/proc` to see what is in use).

## Neovim: languages

The config separates the shared editor from the languages:

- **Shared core:** `lua/plugins/{lsp,conform,treesitter,dap,neotest}.lua`.
  These plugins do the work, but name no language.
- **One file per language:** `lua/plugins/lang/<language>.lua` adds that
  language's servers, formatters, parsers, Mason packages, debugger and test
  adapter to the core through lazy.nvim `opts`. A plugin that serves only one
  language (rustaceanvim, nvim-metals, nvim-dap-python, ...) loads only for
  that language's filetype.
- **Buffer settings:** `after/ftplugin/<filetype>.lua` holds indent, spell,
  the formatter timeout and similar settings. Neovim runs these files only
  for that filetype, which it detects from the file's extension.

So a file starts only the servers and plugins of its own language. A plain
text file starts none.

| Language | Server(s) | Formats on save | Lint |
|---|---|---|---|
| Python | basedpyright, ruff | Ruff: organize imports, format | Ruff |
| Go | gopls, golangci-lint-langserver | goimports, gofumpt | golangci-lint |
| Rust | rust-analyzer (rustaceanvim) | rustfmt | clippy |
| Scala, Java | Metals (nvim-metals) | scalafmt via Metals | compiler |
| Lua | lua_ls (+ lazydev) | stylua | lua_ls |
| JS/TS, JSON | ts_ls | Biome | — |
| C/C++ | clangd | clang-format via clangd | clang-tidy |
| Shell | bash-language-server | shfmt | ShellCheck |
| Markdown | — | Prettier | — |
| YAML | yaml-language-server | Prettier | schema validation |
| TOML | Taplo | Taplo | Taplo |
| Dockerfile | dockerfile-language-server | — | the server |
| Terraform | terraform-ls | `terraform fmt` | terraform-ls |

Formatters follow the project's own config when it has one (`pyproject.toml`
/ `ruff.toml`, `biome.json`, `.editorconfig` for shfmt, `.prettierrc`,
`stylua.toml`, `.scalafmt.conf`, `.clang-format`). Without one, they use this
config's defaults. `scripts/tests/test_nvim_config.sh` checks all of the above
in headless Neovim on a machine with the plugins installed.

Each language server comes from the same toolchain the project builds with,
so the editor and `sbt`/`cargo` agree on compiler and library versions.

**Rust** (`lua/plugins/lang/rust.lua`, rustaceanvim). rust-analyzer is the one
in the project's rustup toolchain, never Mason's. That keeps the server, its
proc-macro server and the std sources (`rust-src`) on the same version as the
compiler the project pins in `rust-toolchain.toml`. Two settings make that hold,
and `install_libraries.sh` applies both:

- mise reads `rust-toolchain.toml` (`idiomatic_version_file_enable_tools`
  includes `rust`). Without it, the global `rust` sets `RUSTUP_TOOLCHAIN`,
  which overrides the project's pin.
- The toolchain has `rust-analyzer` and `rust-src`. For a project pinned to
  another toolchain, run `rustup component add rust-analyzer rust-src` once
  inside it. Neovim says so when the component is missing.

On save, rust-analyzer runs `cargo clippy --workspace --all-targets --all-features`.
Lint levels come only from the project's `[lints]` tables, so the editor and a
CI running the same command agree. It builds into `target/rust-analyzer/`, so it
never waits on, or invalidates, a `cargo build` running in a terminal.
`<leader>n…` runs tests through neotest (`cargo nextest` when installed).

**Scala** (`lua/plugins/lang/scala.lua`, nvim-metals). Metals is installed by
`:MetalsInstall` with coursier (a mise runtime here) and runs on the project's
`JAVA_HOME`.

- Run `:MetalsUpdate` after a Scala release. An older Metals can't fully
  support a newer Scala 3.
- After the build changes (a Scala version bump, a new sbt plugin), run
  `:MetalsImportBuild`. Bloop's exported build otherwise keeps compiling
  with the old settings.
- In Scala buffers, `<leader>nr` and `<leader>nf` pick a test case or suite
  and run it through Metals' already-warm build server.

## Syncing changes

- `scripts/sync_to_host.sh [--dry-run] [--yes]` — copy configs **from this repo to `$HOME`**. Works on WSL, native Linux, and macOS: on WSL it additionally mirrors Alacritty/Neovim configs out to the Windows-native locations (auto-detected, no hardcoded paths); on native Linux/macOS it syncs Alacritty's config to the XDG path instead. Use this after pulling changes.
- `scripts/sync_here.sh [--dry-run] [--yes]` — copy configs **from `$HOME` back into this repo**. Use this after editing configs locally, before committing.

Both scripts use `rsync -a --delete`, which is destructive by nature (anything on the
destination not present in the source gets removed). To keep that safe:
- They prompt for confirmation before touching anything — pass `--yes` to skip the
  prompt (e.g. for automation), or `--dry-run` to preview with no changes at all.
- Anything they would delete or overwrite is moved into a timestamped backup dir
  first (`$HOME/.dotfiles-sync-backup/<timestamp>/`) instead of being destroyed —
  printed at the end of the run if anything was actually backed up.

After copying, `sync_to_host.sh` deletes the caches that were built from the
files it replaced, so nothing keeps serving the old version: the zsh init caches
in `~/.cache/zsh/` and the completion dump, sheldon's `plugins.lock`, and Neovim's
Lua bytecode cache. All of these are rebuilt by the next shell or Neovim start,
so they are not backed up. This is needed because `rsync -a` keeps the repo's
timestamps: a replaced file can look older than a cache built from the file it
replaced, so a timestamp check would not notice the change. It then brings the
installed Neovim plugins in line with the synced `lazy-lock.json`: it installs any
plugin the config added, then runs `:Lazy restore` and `:Lazy clean`, and puts the
repo's lockfile back afterwards, because lazy.nvim rewrites it after each of those.
Under WSL it does the same for the Windows-native Neovim (its `nvim.exe` from the
Windows `PATH`), when that Neovim and its lazy.nvim are installed. All of this
happens only for the parts whose content actually changed (zsh, `.zshrc`,
sheldon, Neovim, the Windows Neovim config; compared by checksum before copying),
so a sync that replaces nothing triggers no rebuild. Parts skipped with
`SYNC_SKIP` keep their caches, and `--dry-run` lists what it would clear without
deleting anything.

## Security notes

**What is pinned.** Code this repo fetches from elsewhere is pinned, so an
upstream change reaches a machine only when a pin here is changed:

- Release binaries the installers download (gitleaks, starship, sheldon, fzf,
  mise): a version and the sha256 of each platform's asset in
  `scripts/lib/pins.sh`; TPM: a commit, also there.
- tmux-resurrect: a release tag in `.tmux.conf`. TPM clones a plugin only when
  it is missing, so after a pin moves, delete `~/.tmux/plugins/<name>` and
  press prefix + I.
- zsh plugins: commits in `.config/sheldon/plugins.toml`. Neovim plugins: the
  commits in `lazy-lock.json`, which syncs restore and never update. Mason's
  package registry: a release tag in `.config/nvim/lua/plugins/lsp.lua`.
- CI: actions by commit SHA and the Python tools by version and sha256
  (`.github/requirements-ci.txt`), both bumped by Dependabot; the Ubuntu
  container images by digest.

`scripts/check_pins.sh` looks up each pin outside Dependabot's reach and
prints a table of those with a newer upstream (exit 1), or that could not be
looked up (exit 2). `.github/workflows/pin-check.yml` runs it every week and
on demand; locally it needs jq and a logged-in `gh` (or `GITHUB_TOKEN`). To
bump a pin, edit it (for a release binary, the version and every sha256: take
them from the release's checksum file and check them against the downloaded
asset), then run the tests.

**Accepted risks.**

- Homebrew is installed with its own installer script from its default
  branch, as upstream documents it.
- tmux-continuum is pinned by commit (`CONTINUUM_COMMIT` in
  `scripts/lib/pins.sh`, cloned by `install_libraries.sh`), not by a release
  tag: its only tag (v3.1.0, 2015) predates the fixes for automatic restore and
  concurrent saves. A machine where TPM cloned it first keeps that checkout.
- blink.cmp downloads its prebuilt fuzzy matcher (a native library) from its
  tagged release, checked only against a sha256 from that same release (see
  `.config/nvim/lua/plugins/completion.lua` for building it from source).
- OSC 52 copy stays on in Alacritty (`osc52 = "OnlyCopy"`): it is how Neovim
  and tmux reach the local clipboard over SSH. Text printed raw to the
  terminal outside tmux, such as a crafted directory name in the prompt, can
  therefore overwrite the clipboard (not read it); check what you paste from
  an untrusted checkout. Inside tmux, programs can't set the clipboard this
  way (`set-clipboard external`).
- rust-analyzer runs a project's build scripts and proc macros, which is
  running its code. It does so only under the path prefixes in
  `vim.g.rust_trusted_roots`, set per machine in `.config/nvim/lua/local/`
  (untracked); elsewhere they are off and Neovim says how to trust a project.
- On git older than 2.42 a repo's `.gitattributes` can still mark a file
  binary, which gitleaks skips.

**gitleaks and a repo's own config.** The hooks ignore the scanned repo's
`.gitleaks.toml` (which could allowlist any path) and `.gitleaksignore` (which
could list any finding), because a clone could otherwise turn its own scan
off. For a repo whose files you have reviewed, opt back in, in that repo:

```bash
git config dotfiles.gitleaksRepoConfig true
```

This is local git config, never committed, so a repo can't do it for itself.

**tmux saved sessions.** tmux-resurrect saves to
`~/.local/share/tmux/resurrect`, which the config creates as mode 700. Pane
contents (scrollback, which can hold anything printed in a terminal) are not
saved; to save them on one machine, put
`set -g @resurrect-capture-pane-contents 'on'` in `~/.tmux.conf.local`. A
`pane_contents.tar.gz` saved before this change stays there until you delete it.

**`claude/CLAUDE.md` is the owner's personal policy.** `sync_to_host.sh`
installs it as `~/.claude/CLAUDE.md`, the instructions Claude Code follows in
every project. It tells Claude to create a branch, commit, push and open a pull
request for any requested change without asking first, and to install plugins
and run other routine commands without asking. Read it before installing it,
or skip it with `SYNC_SKIP=claude-md`.

## Notes

- Secrets, SSH/GPG keys, shell history, and caches are excluded via `.gitignore` and never synced into the repo.
- The Windows user profile path (for WSL-only Alacritty/Neovim syncing) is auto-detected via `cmd.exe`/`wslpath`, not hardcoded. `cmd.exe` is looked up on `PATH` first, then at `C:\Windows\System32`, so it is found even when `/etc/wsl.conf` sets `appendWindowsPath=false`.

## License

MIT — see [LICENSE](LICENSE).
