# dot_files

Personal dotfiles (zsh, Neovim, tmux, Alacritty, Starship, git, Claude Code)
for WSL, native Linux and macOS. The repo is public.

## Layout

| Path | Content |
|---|---|
| `.config/`, `.zshrc`, `.zshenv`, `.tmux.conf`, `alacritty/` | Files as installed under `$HOME` |
| `claude/` | The synced parts of `~/.claude`; `claude/CLAUDE.md` is the user-scope file, not this project's |
| `claude/scripts/hagent.py` | herdr sessions and worktree cleanup (Python, standard library only) |
| `claude/scripts/usage_report.py` | Token-usage report for the usage-tuning skill (standard library only) |
| `claude/scripts/pyrun` | POSIX sh: runs a Python file with Python 3.14+, fail-closed for hooks |
| `claude/hooks/git_guard.py` | Push and merge guard hook (standard library only) |
| `claude/hooks/lint_on_edit.py` | Lint-after-edit hook: shellcheck, `zsh -n`, actionlint (standard library) |
| `.config/git/hooks/` | Global pre-commit/pre-push hooks (gitleaks, then the repo's own hook), via `core.hooksPath` |
| `scripts/` | `install_*.sh`, `sync_to_host.sh` (repo to `$HOME`), `sync_here.sh` (`$HOME` to repo), `check_pins.sh` (outdated pins; weekly in `pin-check.yml`) |
| `scripts/lib/` | Shared shell code for the scripts |
| `scripts/tests/` | Tests |

## Tests

```bash
bash scripts/tests/test_sync_scripts.sh    # install and sync scripts, plus shellcheck
bash scripts/tests/test_git_hooks.sh       # global gitleaks hooks, gitignore and git config (real git + gitleaks)
bash scripts/tests/test_check_pins.sh      # scripts/check_pins.sh with stubbed gh/curl
scripts/check_pins.sh                      # real run: outdated pins (needs jq and gh auth; exit 1 outdated, 2 lookup error)
claude/scripts/pyrun -m unittest discover -s scripts/tests -p 'test_*.py'   # hagent, git_guard, lint_on_edit, usage_report
uvx --python 3.14 coverage run --include=claude/scripts/hagent.py -m unittest discover -s scripts/tests -p test_hagent.py && uvx --python 3.14 coverage report --fail-under=80
# same coverage command for claude/hooks/git_guard.py (test_git_guard.py), claude/hooks/lint_on_edit.py (test_lint_on_edit.py) and claude/scripts/usage_report.py (test_usage_report.py)
OLD_PYTHON="$(uv python find 3.9)" bash scripts/tests/test_python_floor.sh   # pyrun and the 3.14 floor
uvx ruff check .                           # target py314; hooks py39 (ruff.toml)
bash scripts/tests/test_zsh_startup.sh     # zsh startup correctness and timing
bash scripts/tests/test_nvim_config.sh     # Neovim config
```

Shellcheck alone: `shellcheck -S warning scripts/*.sh scripts/lib/*.sh scripts/tests/*.sh claude/*.sh claude/scripts/pyrun .config/starship/*.sh .config/starship/lib/*.sh .config/git/hooks/*`

## Conventions

- `.gitignore` ignores every `*.md`. A new tracked doc or skill needs its own
  `!path` exception there.
- A new synced file needs entries in both sync scripts, the "CLAUDE CODE" or
  matching comment in `scripts/lib/sync_common.sh`, and a test.
- Scripts must run on bash 3.2 (macOS): guard empty arrays as
  `${arr[@]+"${arr[@]}"}`.
- Tests use a throwaway `$HOME` and stubbed commands.
- Workflows declare `contents: read` and pin actions to a commit SHA with a
  `# vX.Y.Z` comment; Dependabot bumps the pins.
- Python: 3.14+ everywhere, run through `claude/scripts/pyrun`, and every
  `.py` file starts with a version check (`test_python_floor.sh` enforces it).
  The hooks keep 3.9-parseable syntax so that check can fail closed.
- Per-machine settings (`~/.claude/*.json`, `.config/zsh/local.d/`) are never
  synced or committed.
