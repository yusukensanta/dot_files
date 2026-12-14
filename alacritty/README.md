# Alacritty Settings

`alacritty.toml` holds the settings shared by every machine. The font is
chosen per machine from a preset in `fonts/`:

| Preset | Font | Default on |
|---|---|---|
| `firacode` | [FiraCode Nerd Font](https://github.com/ryanoasis/nerd-fonts), size 14 | macOS |
| `moralerspace` | [Moralerspace](https://github.com/yuru7/moralerspace) Neon HW, size 11 | Linux, WSL (Windows-native Alacritty) |

## How it works

Alacritty's config has no per-OS conditions and cannot read environment
variables, but it can import other files:

```toml
[general]
import = ["font.toml"]
```

A relative import is resolved from the directory of `alacritty.toml`, and a
missing file is skipped. `sync_to_host.sh` copies the chosen preset next to
`alacritty.toml` as `font.toml` (`~/.config/alacritty/` on Linux and macOS,
`%APPDATA%\alacritty\` under WSL).

`alacritty.toml` must not set `[font]` itself. Alacritty loads the importing
file last, so a font set there would always override the preset.

`font.toml` is generated, so `sync_here.sh` does not copy it back into the
repo. To change a font's size or offset, edit the preset in `fonts/`.

## Choosing, switching and adding a preset

See [Alacritty font](https://github.com/yusukensanta/dot_files#alacritty-font)
in the top-level README.

## Installing the fonts

`./scripts/install_libraries.sh` installs both presets' fonts, so switching
needs no extra install. Each font is installed only if it is missing, and
only where Alacritty runs:

- macOS: the Homebrew casks `font-fira-code-nerd-font` and `font-moralerspace-hw`
- Linux with `alacritty` on `PATH`: the release archive, pinned and checked
  against its sha256, into `~/.local/share/fonts`, then `fc-cache`
- WSL with the Windows `alacritty.exe` on `PATH`: the same archive, into the
  Windows per-user font folder, registered under `HKCU`

`LIBRARIES_SKIP="fonts"` leaves the step out.

## Trade-offs between the presets

- Alacritty does not render ligatures, so FiraCode's ligatures are not shown.
- FiraCode has no Japanese glyphs. macOS falls back to a system font
  (Hiragino), so Japanese text may not line up with the columns. Moralerspace
  HW draws Japanese at exactly two columns.
- Since v2.0.0, every Moralerspace variant includes the Nerd Font icons, so
  both presets show icons in Starship and Neovim.
