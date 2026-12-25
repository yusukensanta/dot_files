#!/usr/bin/env bash
# Headless checks of the Neovim config, one sample file per language:
#   - exactly the expected language servers attach
#   - the expected formatters run on save, with the file's content after the
#     save compared to what that formatter writes
#   - buffer settings from after/ftplugin/ (indent, spell, ...)
#   - a language's plugins load only for that language's files; a plain
#     text file loads none of them and starts no server
#
# Runs against a copy of the repo's .config/nvim, with the plugins and Mason
# packages already installed on this machine (start nvim once, then run
# :MasonToolsInstallSync). Skipped where they are not installed, e.g. CI.
#
# Run: scripts/tests/test_nvim_config.sh
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TESTS_DIR/../.." && pwd)"
DATA="${XDG_DATA_HOME:-$HOME/.local/share}/nvim"

if ! command -v nvim >/dev/null || ! command -v jq >/dev/null \
    || [[ ! -d "$DATA/lazy/lazy.nvim" || ! -d "$DATA/mason/bin" ]]; then
    echo "SKIP: needs nvim, jq, and the config's plugins and Mason packages installed"
    exit 0
fi

PASS=0
FAIL=0
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# A copy, not a symlink: saves made by the tests (and lazy's lockfile
# writes) stay out of the repo.
mkdir -p "$WORK/config"
cp -R "$REPO_ROOT/.config/nvim" "$WORK/config/nvim"
rm -rf "$WORK/config/nvim/lua/local"

# Plugins that belong to one language and must load only for it.
LANG_PLUGINS='["rustaceanvim","nvim-metals","nvim-dap-python","nvim-dap-go","lazydev.nvim","render-markdown.nvim","nvim-ts-autotag","neotest","nvim-dap"]'

# The probe points XDG_CONFIG_HOME at the copy above, which would also hide
# mise's global config: a tool reached through a mise shim (goimports runs
# `go`) then fails with "No version is set for shim". Keep mise on the real one.
MISE_DIR="${MISE_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/mise}"

# probe DIR FILE CLIENTS — opens DIR/FILE, saves it, prints the probe JSON.
probe() {
    rm -f "$WORK/out.json"
    # PROBE_UNSET=VAR: run nvim without VAR in its environment.
    (cd "$1" && { [[ -z "${PROBE_UNSET:-}" ]] || unset "$PROBE_UNSET"; } && XDG_CONFIG_HOME="$WORK/config" MISE_CONFIG_DIR="$MISE_DIR" \
        PROBE_FILE="$2" PROBE_CLIENTS="$3" PROBE_SAVE=1 \
        PROBE_OUT="$WORK/out.json" timeout 180 nvim --headless -c "luafile $TESTS_DIR/nvim_probe.lua" \
        >/dev/null 2>&1)
    cat "$WORK/out.json" 2>/dev/null || echo '{}'
}

# expect DESC JSON JQ_FILTER — passes when the filter yields true.
expect() {
    if [[ "$(jq -r "$3" <<< "$2" 2>/dev/null)" == "true" ]]; then
        echo "  ok - $1"
        PASS=$((PASS + 1))
    else
        echo "  FAIL - $1"
        echo "    got: $(jq -c "{clients, formatters, filetype, shiftwidth, expandtab, loaded: [.loaded[]? | select(IN(${LANG_PLUGINS}[]))], notifications}" <<< "$2" 2>/dev/null)"
        FAIL=$((FAIL + 1))
    fi
}

# expect_file DESC FILE EXPECTED_CONTENT
expect_file() {
    if [[ "$(cat "$2")" == "$3" ]]; then
        echo "  ok - $1"
        PASS=$((PASS + 1))
    else
        echo "  FAIL - $1"
        diff <(printf '%s\n' "$3") "$2" | sed 's/^/    /'
        FAIL=$((FAIL + 1))
    fi
}

# lang_plugins JSON — the language plugins loaded, as a sorted JSON array.
lang_plugins_is() { echo "[.loaded[] | select(IN(${LANG_PLUGINS}[]))] == ($1 | sort)"; }

s="$WORK/samples"
mkdir -p "$s"/{txt,txtec,py,go,rs/src,ts,tsproj,json,sh,md,yaml,toml,docker,tf,c,scala,diff}

echo "== plain text: nothing language-specific =="
printf 'hello   \n' > "$s/txt/notes.txt"
out="$(probe "$s/txt" notes.txt "")"
expect "no language server attaches" "$out" '.clients == []'
expect "no language plugin loads" "$out" "$(lang_plugins_is '[]')"
expect_file "trailing whitespace is kept (no formatter, no .editorconfig)" "$s/txt/notes.txt" "hello   "
printf 'root = true\n[*]\ntrim_trailing_whitespace = true\n' > "$s/txtec/.editorconfig"
printf 'hello   \n' > "$s/txtec/notes.txt"
probe "$s/txtec" notes.txt "" >/dev/null
expect_file "trailing whitespace is stripped when the project's .editorconfig asks" "$s/txtec/notes.txt" "hello"

echo "== Python =="
printf 'import sys\nimport os\nimport json\n\ndef f( a,b ):\n    return os.path.join(a,b)\nprint(f(sys.argv[0],"x"))\n' > "$s/py/main.py"
out="$(probe "$s/py" main.py "basedpyright,ruff")"
expect "basedpyright and ruff attach" "$out" '.clients == ["basedpyright","ruff"]'
expect "Ruff lints" "$out" '.diagnostic_sources | index("Ruff") != null'
expect "conform: organize imports, then format" "$out" '.formatters == ["ruff_organize_imports","ruff_format"]'
expect "indent 4, ruler at 88" "$out" '.shiftwidth == 4 and .expandtab and .colorcolumn == "88"'
expect "only the Python debugger plugin loads" "$out" "$(lang_plugins_is '["nvim-dap-python","nvim-dap"]')"
expect "debugpy is registered as the python debug adapter" "$out" '.dap_adapters | index("python") != null'
expect_file "saved file: imports sorted, formatted" "$s/py/main.py" "$(printf 'import json\nimport os\nimport sys\n\n\ndef f(a, b):\n    return os.path.join(a, b)\n\n\nprint(f(sys.argv[0], "x"))')"

echo "== Go =="
printf 'module example.com/demo\n\ngo 1.25\n' > "$s/go/go.mod"
printf 'package main\n\nimport (\n"os"\n"fmt"\n"strings"\n)\n\nfunc main(){\nfmt.Println(os.Args)\n}\n' > "$s/go/main.go"
out="$(probe "$s/go" main.go "gopls,golangci_lint_ls")"
expect "gopls and golangci-lint attach" "$out" '.clients == ["golangci_lint_ls","gopls"]'
expect "conform: goimports, then gofumpt" "$out" '.formatters == ["goimports","gofumpt"]'
expect "tabs, 4 wide" "$out" '.shiftwidth == 4 and (.expandtab | not)'
expect "only the Go debugger plugin loads" "$out" "$(lang_plugins_is '["nvim-dap-go","nvim-dap"]')"
expect "delve is registered as the go debug adapter" "$out" '.dap_adapters | index("go") != null'
expect_file "saved file: unused import dropped, imports sorted, formatted" "$s/go/main.go" "$(printf 'package main\n\nimport (\n\t"fmt"\n\t"os"\n)\n\nfunc main() {\n\tfmt.Println(os.Args)\n}')"

echo "== Rust =="
printf '[package]\nname = "demo"\nversion = "0.1.0"\nedition = "2024"\n' > "$s/rs/Cargo.toml"
printf 'fn main(){let x=1;println!("{x}");}\n' > "$s/rs/src/main.rs"
# A build script that leaves a marker: proof of whether project code ran.
printf 'fn main() { std::fs::write(concat!(env!("CARGO_MANIFEST_DIR"), "/BUILD_RS_RAN"), "").unwrap(); }\n' > "$s/rs/build.rs"
# expect_build_rs DESC yes|no — whether the sample crate's build.rs has run.
expect_build_rs() {
    local ran=no
    [[ -e "$s/rs/BUILD_RS_RAN" ]] && ran=yes
    if [[ "$ran" == "$2" ]]; then
        echo "  ok - $1"
        PASS=$((PASS + 1))
    else
        echo "  FAIL - $1 (build.rs ran: $ran)"
        FAIL=$((FAIL + 1))
    fi
}
untrusted_notice='[.notifications[] | select(.msg | test("rust_trusted_roots"))] | length'
# Untrusted (no lua/local): long enough for rust-analyzer and rustaceanvim's
# DAP autoload to have started and built, were they going to.
out="$(PROBE_SETTLE_MS=6000 probe "$s/rs" src/main.rs "")"
expect "untrusted root (no lua/local): rust-analyzer does not start" "$out" '.clients == [] and .rust == null'
expect_build_rs "untrusted root: the crate's build.rs never runs" no
expect "untrusted root: one notice naming vim.g.rust_trusted_roots" "$out" "$untrusted_notice == 1"
expect "conform: rustfmt" "$out" '.formatters == ["rustfmt"]'
expect "indent 4" "$out" '.shiftwidth == 4 and .expandtab'
expect "rustaceanvim loads, no other language plugin" "$out" "$(lang_plugins_is '["rustaceanvim"]')"
expect_file "saved file: formatted" "$s/rs/src/main.rs" "$(printf 'fn main() {\n    let x = 1;\n    println!("{x}");\n}')"
# The trust list comes from the host-local lua/local/init.lua, as on a real
# machine. A prefix that is only a string prefix of the root ("rs" vs "r")
# does not trust it.
mkdir -p "$WORK/config/nvim/lua/local"
printf 'vim.g.rust_trusted_roots = { "%s", "~/no-such-dir" }\n' "$s/r" > "$WORK/config/nvim/lua/local/init.lua"
out="$(PROBE_WAIT_MS=0 probe "$s/rs" src/main.rs "")"
expect "a sibling with the same string prefix is not trusted" "$out" '.clients == [] and ('"$untrusted_notice"' == 1)'
# Empty and relative entries (e.g. { vim.env.WORK or "" }) trust nothing.
printf 'vim.g.rust_trusted_roots = { "", ".", "samples", 42 }\n' > "$WORK/config/nvim/lua/local/init.lua"
out="$(PROBE_WAIT_MS=0 probe "$s/rs" src/main.rs "")"
expect "empty, relative and non-string entries trust nothing" "$out" '.clients == []'
# A trusted member under an untrusted workspace Cargo.toml: cargo would use
# the workspace, so the member alone is not enough.
mkdir -p "$s/rsws/member/src"
printf '[workspace]\nmembers = ["member"]\n' > "$s/rsws/Cargo.toml"
printf '[package]\nname = "member"\nversion = "0.1.0"\nedition = "2024"\n' > "$s/rsws/member/Cargo.toml"
printf 'fn main() {}\n' > "$s/rsws/member/src/main.rs"
printf 'vim.g.rust_trusted_roots = { "%s" }\n' "$s/rsws/member" > "$WORK/config/nvim/lua/local/init.lua"
out="$(PROBE_WAIT_MS=0 probe "$s/rsws/member" src/main.rs "")"
expect "trusted crate inside an untrusted workspace: not started" "$out" '.clients == []'
printf 'vim.g.rust_trusted_roots = { "%s" }\n' "$s/" > "$WORK/config/nvim/lua/local/init.lua"
# 15 s: the DAP autoload builds each debuggable before adding its config.
out="$(PROBE_SETTLE_MS=15000 probe "$s/rs" src/main.rs "rust-analyzer")"
expect "trusted root (a parent, trailing slash): rust-analyzer attaches, once" "$out" '.clients == ["rust-analyzer"]'
expect_build_rs "trusted root: build scripts run, as before" yes
expect "trusted root: DAP autoload loads nvim-dap, as before" "$out" "$(lang_plugins_is '["rustaceanvim","nvim-dap"]')"
expect "trusted root: today's settings, clippy on save" "$out" \
    '.rust == {id: .rust.id, build_scripts: "default", proc_macro: "default", check_on_save: "default", check_command: "clippy"}'
expect "trusted root: no untrusted notice" "$out" "$untrusted_notice == 0"
expect "trusted root: DAP configs for the debuggables, also loaded once rust-analyzer is ready" "$out" \
    '.rust_on_initialized and ([.dap_rust[] | select(startswith("Cargo:"))] | length > 0)'
rm -rf "$WORK/config/nvim/lua/local"
out="$(PROBE_RUST_TRUST="$s/rs" probe "$s/rs" src/main.rs "")"
expect "untrusted, then trusted + :RustAnalyzer start: rust-analyzer starts with today's settings" "$out" \
    '.rust == null and .rust_after_trust.check_command == "clippy" and .rust_after_trust.build_scripts == "default"'
# An untrusted crate whose rust-toolchain.toml names a path toolchain with a
# fake rustfmt: the rustup proxy would run it (with RUSTUP_TOOLCHAIN unset,
# as outside mise). rustfmt must run with the user's default toolchain, or
# not at all when rustup has none.
fake="$WORK/fake-toolchain"
mkdir -p "$fake/bin" "$s/rsfake/src" "$WORK/empty-rustup"
printf '#!/bin/sh\ntouch "%s/FAKE_RAN"\ncat\n' "$fake" > "$fake/bin/rustfmt"
printf '#!/bin/sh\necho fake\n' > "$fake/bin/rustc"
chmod +x "$fake/bin/rustfmt" "$fake/bin/rustc"
printf '[toolchain]\npath = "%s"\n' "$fake" > "$s/rsfake/rust-toolchain.toml"
printf '[package]\nname = "fake"\nversion = "0.1.0"\nedition = "2021"\n' > "$s/rsfake/Cargo.toml"
printf 'fn main(){}\n' > "$s/rsfake/src/main.rs"
out="$(PROBE_UNSET=RUSTUP_TOOLCHAIN PROBE_WAIT_MS=0 probe "$s/rsfake" src/main.rs "")"
if [[ ! -e "$fake/FAKE_RAN" ]]; then
    echo "  ok - untrusted crate: its path toolchain's rustfmt does not run"
    PASS=$((PASS + 1))
else
    echo "  FAIL - untrusted crate: its path toolchain's rustfmt ran"
    FAIL=$((FAIL + 1))
fi
expect_file "untrusted crate: formatted by the default toolchain's rustfmt" "$s/rsfake/src/main.rs" 'fn main() {}'
printf 'fn main(){}\n' > "$s/rsfake/src/main.rs"
out="$(RUSTUP_HOME="$WORK/empty-rustup" PROBE_UNSET=RUSTUP_TOOLCHAIN PROBE_WAIT_MS=0 probe "$s/rsfake" src/main.rs "")"
if [[ ! -e "$fake/FAKE_RAN" ]]; then
    echo "  ok - no rustup default toolchain: the path toolchain's rustfmt still does not run"
    PASS=$((PASS + 1))
else
    echo "  FAIL - no rustup default toolchain: the path toolchain's rustfmt ran"
    FAIL=$((FAIL + 1))
fi
expect "no rustup default toolchain: rustfmt skipped with one notice" "$out" \
    '[.notifications[] | select(.msg | test("rustfmt skipped"))] | length == 1'
expect_file "no rustup default toolchain: file left as written" "$s/rsfake/src/main.rs" 'fn main(){}'

echo "== Lua (inside this config, which has a stylua.toml) =="
lua_file="$WORK/config/nvim/lua/probe_sample.lua"
printf 'local M = {}\nfunction M.f(a, b)\n    if a then return b end\nend\nreturn M\n' > "$lua_file"
out="$(probe "$WORK/config/nvim" lua/probe_sample.lua "lua_ls")"
expect "lua_ls attaches" "$out" '.clients == ["lua_ls"]'
expect "conform: stylua" "$out" '.formatters == ["stylua"]'
expect "lazydev loads, no other language plugin" "$out" "$(lang_plugins_is '["lazydev.nvim"]')"
expect_file "saved file: 2-space indent from stylua.toml, not tabs" "$lua_file" "$(printf 'local M = {}\nfunction M.f(a, b)\n  if a then\n    return b\n  end\nend\nreturn M')"
rm -f "$lua_file"

echo "== TypeScript =="
printf 'const x = {a:1,b:2}\nfunction f(a:number){return a+1}\nexport {x,f}\n' > "$s/ts/t.ts"
out="$(probe "$s/ts" t.ts "ts_ls")"
expect "ts_ls attaches" "$out" '.clients == ["ts_ls"]'
expect "conform: biome" "$out" '.formatters == ["biome"]'
expect "no language plugin loads" "$out" "$(lang_plugins_is '[]')"
expect_file "saved file: this config's biome.json (no project config)" "$s/ts/t.ts" "$(printf 'const x = { a: 1, b: 2 };\nfunction f(a: number) {\n  return a + 1;\n}\nexport { x, f };')"
printf '{ "formatter": { "indentStyle": "tab", "lineWidth": 40 } }\n' > "$s/tsproj/biome.json"
printf 'export function f(a: number, b: number, c: number) { return a + b + c; }\n' > "$s/tsproj/t.ts"
out="$(probe "$s/tsproj" t.ts "ts_ls")"
expect_file "saved file: the project's biome.json wins (tabs, width 40)" "$s/tsproj/t.ts" "$(printf 'export function f(\n\ta: number,\n\tb: number,\n\tc: number,\n) {\n\treturn a + b + c;\n}')"

echo "== JSON =="
printf '{"a":1,\n"b":[1,2,3]}\n' > "$s/json/t.json"
out="$(probe "$s/json" t.json "")"
expect "conform: biome" "$out" '.formatters == ["biome"]'
expect_file "saved file: formatted" "$s/json/t.json" '{ "a": 1, "b": [1, 2, 3] }'

echo "== Shell =="
printf '#!/bin/bash\nif [ -n "$1" ]; then\necho $1\nfi\n' > "$s/sh/t.sh"
out="$(probe "$s/sh" t.sh "bashls")"
expect "bash-language-server attaches" "$out" '.clients == ["bashls"]'
expect "ShellCheck reports through it" "$out" '.diagnostic_sources | index("shellcheck") != null'
expect "conform: shfmt; indent 4" "$out" '.formatters == ["shfmt"] and .shiftwidth == 4'
expect_file "saved file: formatted with this config's flags" "$s/sh/t.sh" "$(printf '#!/bin/bash\nif [ -n "$1" ]; then\n    echo $1\nfi')"
printf 'root = true\n[*.sh]\nindent_style = tab\n' > "$s/sh/.editorconfig"
printf '#!/bin/bash\nif [ -n "$1" ]; then\necho $1\nfi\n' > "$s/sh/t.sh"
probe "$s/sh" t.sh "bashls" >/dev/null
expect_file "saved file: the project's .editorconfig wins (tabs)" "$s/sh/t.sh" "$(printf '#!/bin/bash\nif [ -n "$1" ]; then\n\techo $1\nfi')"

echo "== Markdown =="
printf '# Title\n\n* item one\n* item two\n\nhard  \nbreak\n' > "$s/md/t.md"
out="$(probe "$s/md" t.md "")"
expect "conform: prettier" "$out" '.formatters == ["prettier"]'
expect "indent 2, spell on" "$out" '.shiftwidth == 2 and .spell'
expect "render-markdown loads, no other language plugin" "$out" "$(lang_plugins_is '["render-markdown.nvim","nvim-ts-autotag"]')"
expect_file "saved file: formatted, hard line break kept" "$s/md/t.md" "$(printf '# Title\n\n- item one\n- item two\n\nhard  \nbreak')"

echo "== YAML / TOML / Dockerfile / Terraform / C =="
printf 'a:   1\nb:\n    - x\n' > "$s/yaml/t.yaml"
out="$(probe "$s/yaml" t.yaml "yamlls")"
expect "YAML: yaml-language-server, prettier" "$out" '.clients == ["yamlls"] and .formatters == ["prettier"]'
expect_file "YAML saved file: formatted" "$s/yaml/t.yaml" "$(printf 'a: 1\nb:\n  - x')"
printf 'a=1\n[s]\nb   =   "x"\n' > "$s/toml/t.toml"
out="$(probe "$s/toml" t.toml "taplo")"
expect "TOML: taplo as server and formatter" "$out" '.clients == ["taplo"] and .formatters == ["taplo"]'
expect_file "TOML saved file: formatted" "$s/toml/t.toml" "$(printf 'a = 1\n[s]\nb = "x"')"
printf 'FROM alpine\nRUN echo hi\n' > "$s/docker/Dockerfile"
out="$(probe "$s/docker" Dockerfile "dockerls")"
expect "Dockerfile: dockerfile-language-server" "$out" '.clients == ["dockerls"] and .filetype == "dockerfile"'
printf 'variable "a" {\ndefault = 1\n}\n' > "$s/tf/main.tf"
out="$(probe "$s/tf" main.tf "terraformls")"
expect "Terraform: terraform-ls attaches" "$out" '.clients == ["terraformls"]'
# terraform fmt needs the terraform CLI (a mise runtime); conform leaves an
# unavailable formatter out.
if command -v terraform >/dev/null; then
    expect "Terraform: terraform fmt" "$out" '.formatters == ["terraform_fmt"]'
    expect_file "Terraform saved file: formatted" "$s/tf/main.tf" "$(printf 'variable "a" {\n  default = 1\n}')"
else
    echo "  skip - terraform fmt (no terraform CLI on PATH)"
fi
printf '#include <stdio.h>\nint main(){printf("hi\\n");return 0;}\n' > "$s/c/t.c"
out="$(probe "$s/c" t.c "clangd")"
expect "C: clangd attaches" "$out" '.clients == ["clangd"]'
expect_file "C saved file: formatted by clangd (LSP fallback)" "$s/c/t.c" "$(printf '#include <stdio.h>\nint main() {\n  printf("hi\\n");\n  return 0;\n}')"

echo "== Scala =="
printf 'object A:\n  def f = 1\n' > "$s/scala/A.scala"
out="$(PROBE_SETTLE_MS=0 probe "$s/scala" A.scala "metals")"
expect "Metals attaches" "$out" '.clients == ["metals"]'
expect "Metals gets a longer save timeout" "$out" '.format_timeout_ms == 3000'
expect "nvim-metals loads (with its nvim-dap), no other language plugin" "$out" "$(lang_plugins_is '["nvim-metals","nvim-dap"]')"

echo "== neotest: every language's adapter, set up on first use =="
printf 'def test_a():\n    assert True\n' > "$s/py/test_a.py"
out="$(PROBE_NEOTEST=1 probe "$s/py" test_a.py "")"
expect "Python, Go and Rust adapters" "$out" '.neotest_adapters == (["neotest-python","neotest-golang","rustaceanvim"] | sort)'
expect "Go tests run through gotestsum" "$out" '.golang_runner == "gotestsum"'

echo "== diff: trailing whitespace kept (no formatter) =="
printf -- '--- a/x\n+++ b/x\n@@ -1,3 +1,3 @@\n a\n \n-b\n+c\n' > "$s/diff/t.diff"
out="$(probe "$s/diff" t.diff "")"
expect_file "a blank context line keeps its space" "$s/diff/t.diff" "$(printf -- '--- a/x\n+++ b/x\n@@ -1,3 +1,3 @@\n a\n \n-b\n+c')"

echo "== keymaps (Python buffer, LSP attached, VeryLazy plugins loaded) =="
out="$(PROBE_KEYMAPS=1 probe "$s/py" main.py "basedpyright,ruff")"
expect "Select mode: < > <Space> are typed as text (snippet placeholders)" "$out" \
    '[.maps["s <"], .maps["s >"], .maps["s <Space>"]] == ["", "", ""]'
expect "Visual mode: < reselects, <Space> is the leader" "$out" \
    '.maps["x <"] == "Indent left and reselect" and (.maps["x <Space>"] | ascii_downcase) == "<nop>"'
expect "<Esc> clears the search highlight" "$out" '.maps["n <Esc>"] == "Keymaps - Clear search highlight and multicursors"'
expect "<C-t> <C-n> <C-p> L <M-l> are Neovim's own again" "$out" \
    '[.maps["n <C-T>"], .maps["n <C-N>"], .maps["n <C-P>"], .maps["n L"], .maps["i <M-l>"]] == ["", "", "", "", ""]'
expect "]t [t ]T [T are Neovim's tag navigation" "$out" \
    '[.maps["n ]t"], .maps["n [t"], .maps["n ]T"], .maps["n [T"]] | all(test("tnext|tprevious|tlast|trewind"))'
expect "]n/[n jump between failed tests" "$out" '.maps["n ]n"] == "Test - Jump next failed" and .maps["n [n"] == "Test - Jump prev failed"'
expect "]b/[b follow barbar's order" "$out" '.maps["n ]b"] == "Next Buffer" and .maps["n [b"] == "Previous Buffer"'
expect "]]/[[ are the Python ftplugin's" "$out" \
    '(.maps["n ]]"] | test("Python_jump")) and (.maps["n [["] | test("Python_jump"))'
expect "]u/[u jump to the next/prev reference (snacks.words)" "$out" \
    '.maps["n ]u"] == "Next reference" and .maps["n [u"] == "Prev reference"'
expect "no key is both a mapping and a prefix (<Space>l)" "$out" \
    '.maps["n <Space>l"] == "" and .maps["n <Space>L"] == "Show lazy.nvim menu"'
expect "removed duplicates: <Space>lf ds dd hu q xs" "$out" \
    '[.maps["n <Space>lf"], .maps["n <Space>ds"], .maps["n <Space>dd"], .maps["n <Space>hu"], .maps["n <Space>q"], .maps["n <Space>xs"]] == ["", "", "", "", "", ""]'
expect "<Space>gy/gY: git permalink (snacks.gitbrowse), also in Visual mode" "$out" \
    '.maps["n <Space>gy"] == "Git - Yank permalink" and .maps["x <Space>gy"] == "Git - Yank permalink" and .maps["n <Space>gY"] == "Git - Open permalink"'
expect "diagnostics toggle is <Space>ux" "$out" '.maps["n <Space>ux"] == "LSP - Toggle Diagnostics"'
expect "Visual-mode maps: <Space>hs <Space>cf <Space>ca" "$out" \
    '.maps["x <Space>hs"] != "" and .maps["x <Space>cf"] == "Format buffer" and .maps["x <Space>ca"] == "LSP - Code Action"'
expect "Visual mode: S is flash's, nvim-surround is on gs and gS" "$out" \
    '.maps["x S"] == "Flash: treesitter select" and .maps["x gs"] == "Surround selection" and .maps["x gS"] == "Surround selection, on new lines"'
expect "<Space><Tab> opens a new tab page" "$out" \
    '.maps["n <Space><Tab>"] == "Keymaps - New tab page" and .tabs_opened == 1'
expect "claudecode.nvim: <Space>C is its own prefix (Aerial keeps <Space>a)" "$out" \
    '.maps["n <Space>Cc"] == "Claude: toggle terminal" and .maps["n <Space>CC"] == "Claude: continue last session" and .maps["n <Space>Ca"] == "Claude: accept diff" and .maps["v <Space>Cs"] == "Claude: send selection" and .maps["n <Space>ao"] == "Aerial: toggle outline"'
expect "<Space>s is search/replace only (grug-far on sr/sw)" "$out" \
    '.maps["n <Space>sr"] == "Search and replace (project)" and .maps["x <Space>sr"] == "Search and replace: selection" and .maps["n <Space>sw"] == "Search and replace: word under cursor" and ([.maps["n <Space>ss"], .maps["n <Space>sS"], .maps["n <Space>sz"], .maps["n <Space>sn"], .maps["n <Space>sb"]] == ["", "", "", "", ""])'
expect "snacks notifier/scratch/zen under <Space>u" "$out" \
    '.maps["n <Space>un"] == "Snacks: notification history" and .maps["n <Space>uN"] == "Snacks: dismiss notifications" and .maps["n <Space>us"] == "Snacks: toggle scratch buffer" and .maps["n <Space>uS"] == "Snacks: select scratch buffer" and .maps["n <Space>uz"] == "Snacks: zen mode"'
expect "Neogit status is on <Space>gg only, no fold peek on zK" "$out" \
    '.maps["n <Space>gg"] == "Neogit - Open" and .maps["n <Space>gs"] == "" and .maps["n zK"] == ""'
expect "<Esc> clears multicursors" "$out" '.cursors_before_esc == 1 and .cursors_after_esc == 0'
expect "<Space>ud asks for two paths; cancelling opens nothing" "$out" '.difftool_opened == [["dir one", "dir two"]]'
expect "<Space>li opens the LSP health report" "$out" '.li_filetype == "checkhealth"'
expect "Undotree stays on <Space>uu" "$out" '.maps["n <Space>uu"] == "Undotree - Toggle undo history"'
printf 'import os\n\nprint(os.sep)\nprint(os.name)\n' > "$s/py/refs.py"
out="$(PROBE_REFJUMP=1,7 probe "$s/py" refs.py "basedpyright,ruff")"
expect "]u from os on line 1 lands on line 3, [u comes back to line 1" "$out" \
    '.ref_count == 3 and .after_next == 3 and .after_prev == 1'

echo "== folding (built-in: language server, else treesitter) =="
printf 'package main\n\nfunc f() int {\n\tif true {\n\t\treturn 1\n\t}\n\treturn 2\n}\n' > "$s/go/fold.go"
out="$(PROBE_FOLD=3 probe "$s/go" fold.go "gopls")"
expect "Go: gopls' fold ranges, open at first; zM closes, zR opens" "$out" \
    '.fold.method == "expr" and (.fold.expr | test("lsp")) and .fold.closed_on_open == -1 and .fold.first == 3 and .fold.after_zR == -1'
expect "fold text: first line and the number of hidden lines" "$out" \
    '.fold.text | (startswith("func f() int {") and test(" 4 lines$"))'
expect "gopls stopped: back to treesitter folds" "$out" '(.fold.stopped.expr | test("treesitter")) and .fold.stopped.level > 0'
out="$(PROBE_HIDE=1 PROBE_FOLD=3 probe "$s/go" fold.go "gopls")"
expect "a buffer shown only after gopls attached gets its folds" "$out" '.fold.expr | test("lsp")'
{ printf '{ "a": [%s 1],\n' "$(printf '1,%.0s' {1..8000})"; printf '  "k%s": 1,\n' {1..60}; printf '  "z": 1\n}\n'; } > "$s/yaml/long.json"
out="$(PROBE_FOLD=1 probe "$s/yaml" long.json "")"
expect "fold text of a 16 kB line is quick" "$out" '.treesitter and (.fold.text | test(" lines$")) and .fold.text_ms < 200'
printf 'a:\n  b: 1\n  c: 2\nd: 3\n' > "$s/yaml/fold.yaml"
out="$(PROBE_FOLD=1 PROBE_WAIT_MS=0 PROBE_SETTLE_MS=0 probe "$s/yaml" fold.yaml "")"
expect "YAML: the block folds" "$out" '.fold.first == 1 and .fold.last == 3 and (.fold.text | test("^a:.*2 lines$"))'
printf '# One\n\ntext\n\n# Two\n\nmore\n' > "$s/md/fold.md"
out="$(PROBE_FOLD=1 probe "$s/md" fold.md "")"
expect "Markdown, no language server: treesitter folds the section" "$out" \
    '.clients == [] and (.fold.expr | test("treesitter")) and .fold.first == 1 and .fold.after_zR == -1'

echo "== files changed on disk, directories, yank =="
printf 'before\n' > "$s/txt/reload.txt"
out="$(PROBE_RELOAD=after probe "$s/txt" reload.txt "")"
expect "a file changed by another process reloads by itself, with a notice" "$out" \
    '.reloaded and ([.notifications[] | select(.msg | test("File reloaded: .*reload.txt"))] | length > 0)'
expect "the yank highlight uses no deprecated function" "$out" '.yank_deprecated == []'
dir_ft="$(cd "$s" && XDG_CONFIG_HOME="$WORK/config" MISE_CONFIG_DIR="$MISE_DIR" timeout 60 nvim --headless txt \
    -c 'lua vim.wait(1000, function() return vim.bo.filetype == "oil" end) io.stdout:write(vim.bo.filetype)' -c 'qa!' 2>/dev/null)"
expect "nvim DIR opens Oil, not the built-in directory browser" "{\"ft\": \"$dir_ft\"}" '.ft == "oil"'

echo "== supply-chain pins =="
lsp_lua="$REPO_ROOT/.config/nvim/lua/plugins/lsp.lua"
registry_lines="$(grep -c 'github:mason-org/mason-registry@' "$lsp_lua")"
registry="$(grep -o '"github:mason-org/mason-registry@[^"]*"' "$lsp_lua" | head -n 1)"
out="$(probe "$s/txt" notes.txt "")"
expect "Mason registry pinned to a release tag, on exactly one line of lsp.lua" "$out" \
    "$registry_lines == 1 and .mason_registries == [$registry] and (.mason_registries[0] | test(\"^github:mason-org/mason-registry@[0-9A-Za-z._-]+\$\"))"
# plantuml-previewer reads g:plantuml_previewer#plantuml_jar_path (its
# autoload); a candidate jar under a throwaway $HOME must land there.
mkdir -p "$WORK/home"
: > "$WORK/home/plantuml.jar"
jar="$(HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/config" XDG_DATA_HOME="$(dirname "$DATA")" \
    XDG_STATE_HOME="$WORK/home/state" XDG_CACHE_HOME="$WORK/home/cache" \
    timeout 60 nvim --headless \
    -c 'lua io.stdout:write(tostring(vim.g["plantuml_previewer#plantuml_jar_path"]))' -c 'qa!' 2>/dev/null)"
if [[ "$jar" == "$WORK/home/plantuml.jar" ]] \
    && ! grep -rq 'plantuml_previewer_plantuml_jar_path' "$REPO_ROOT/.config/nvim"; then
    echo "  ok - plantuml jar path set as g:plantuml_previewer#plantuml_jar_path"
    PASS=$((PASS + 1))
else
    echo "  FAIL - plantuml jar path set as g:plantuml_previewer#plantuml_jar_path (got: $jar)"
    FAIL=$((FAIL + 1))
fi

echo "== lazy.nvim bootstrap pinned to lazy-lock.json =="
# helpers/lazy_bootstrap.lua against a throwaway repo with two commits: the
# lockfile pins the first, so a clone left on the branch tip fails. Then,
# when GitHub is reachable, a real clone at this config's lockfile commit.
lock_commit="$(jq -r '.["lazy.nvim"].commit' "$REPO_ROOT/.config/nvim/lazy-lock.json")"
fixture="$WORK/lazy-fixture"
git init -q "$fixture"
mkdir -p "$fixture/lua/lazy"
for n in 1 2; do
    echo "return $n" > "$fixture/lua/lazy/init.lua"
    git -C "$fixture" add lua
    git -C "$fixture" -c user.name=t -c user.email=t@example.invalid commit -q --no-verify -m "c$n"
    [[ "$n" -eq 1 ]] && fixture_pin="$(git -C "$fixture" rev-parse HEAD)"
done
network=0
if timeout 15 git ls-remote https://github.com/folke/lazy.nvim.git HEAD >/dev/null 2>&1; then
    network=1
fi
cat > "$WORK/bootstrap_test.lua" <<'EOF'
local cfg, work, fixture, pin, network = arg[1], arg[2], arg[3], arg[4], arg[5] == "1"
package.path = cfg .. "/lua/?.lua;" .. package.path
local b = require("helpers.lazy_bootstrap")
local n = 0
local function lock(text)
  n = n + 1
  local p = work .. "/lock-" .. n .. ".json"
  local f = assert(io.open(p, "w"))
  f:write(text)
  f:close()
  return p
end
local function run(name, lockfile, repo, fn, setup)
  local path = work .. "/boot-" .. name .. "/lazy.nvim"
  if setup then
    setup(path)
  end
  local ok, err = b[fn or "install"](path, lockfile, repo)
  local head = vim.system({ "git", "-C", path, "rev-parse", "HEAD" }, { text = true }):wait()
  return { ok = ok, err = err or vim.NIL, exists = vim.uv.fs_stat(path) ~= nil,
    tmp_exists = vim.uv.fs_stat(path .. ".tmp") ~= nil,
    marker = vim.uv.fs_stat(path .. "/marker") ~= nil,
    head = head.code == 0 and vim.trim(head.stdout) or vim.NIL }
end
local repo = "file://" .. fixture
local pin_lock = lock('{"lazy.nvim": {"branch": "main", "commit": "' .. pin .. '"}}')
local res = {
  -- A clone interrupted before checkout (an older bootstrap's state) and a
  -- leftover .tmp: ensure() replaces both with a pinned install.
  interrupted = run("interrupted", pin_lock, repo, "ensure", function(path)
    vim.system({ "git", "clone", "-q", "--no-checkout", repo, path }):wait()
    vim.fn.mkdir(path .. ".tmp", "p")
  end),
  -- A working install is left as it is (lazy's restore pins it).
  existing = run("existing", pin_lock, repo, "ensure", function(path)
    vim.fn.mkdir(path .. "/lua/lazy", "p")
    vim.fn.writefile({}, path .. "/lua/lazy/init.lua")
    vim.fn.writefile({}, path .. "/marker")
  end),
  pinned = run("pinned", lock('{"lazy.nvim": {"branch": "main", "commit": "' .. pin .. '"}}'), repo),
  no_lockfile = run("nolock", work .. "/missing.json", repo),
  no_entry = run("noentry", lock('{"other": {"commit": "' .. pin .. '"}}'), repo),
  option_like = run("optlike", lock('{"lazy.nvim": {"commit": "--upload-pack=touch /tmp/x"}}'), repo),
  unknown_commit = run("unknown", lock('{"lazy.nvim": {"commit": "' .. string.rep("0", 40) .. '"}}'), repo),
  github = network and run("github", cfg .. "/lazy-lock.json") or vim.NIL,
}
io.stdout:write(vim.json.encode(res))
EOF
out="$(cd "$WORK" && timeout 300 nvim --clean -l "$WORK/bootstrap_test.lua" \
    "$WORK/config/nvim" "$WORK" "$fixture" "$fixture_pin" "$network" 2>/dev/null)"
expect "clone checks out the locked commit, not the branch tip, via a .tmp dir" "$out" \
    ".pinned.ok and .pinned.head == \"$fixture_pin\" and (.pinned.tmp_exists | not)"
expect "interrupted clone (no checkout) and stale .tmp: replaced by a pinned install" "$out" \
    ".interrupted.ok and .interrupted.head == \"$fixture_pin\" and (.interrupted.tmp_exists | not)"
expect "existing working install: left as it is" "$out" '.existing.ok and .existing.marker'
expect "no lockfile: refused before cloning, nothing left behind" "$out" \
    '(.no_lockfile.ok | not) and (.no_lockfile.err | test("cannot read")) and (.no_lockfile.exists | not)'
expect "no lazy.nvim entry, or a non-hex commit: refused, nothing cloned" "$out" \
    '(.no_entry.ok | not) and (.no_entry.exists | not) and (.option_like.ok | not) and (.option_like.exists | not)'
expect "commit missing upstream: checkout fails, partial clone removed" "$out" \
    '(.unknown_commit.ok | not) and (.unknown_commit.err | test("checkout")) and (.unknown_commit.exists | not) and (.unknown_commit.tmp_exists | not)'
if [[ "$network" -eq 1 ]]; then
    expect "GitHub clone lands on lazy-lock.json's commit ($lock_commit)" "$out" \
        ".github.ok and .github.head == \"$lock_commit\""
else
    echo "  SKIP - github.com unreachable; real lazy.nvim clone not checked"
fi
# Through config/lazy.lua: an incomplete lazy.nvim (interrupted clone) is not
# loaded; with no pin it stops, loads no plugin, still starts.
mkdir -p "$WORK/nolock" "$WORK/nolock/data/nvim/lazy/lazy.nvim/.git"
cp -R "$WORK/config/nvim" "$WORK/nolock/nvim"
jq 'del(.["lazy.nvim"])' "$REPO_ROOT/.config/nvim/lazy-lock.json" > "$WORK/nolock/nvim/lazy-lock.json"
msg="$(XDG_CONFIG_HOME="$WORK/nolock" XDG_DATA_HOME="$WORK/nolock/data" XDG_STATE_HOME="$WORK/nolock/state" \
    XDG_CACHE_HOME="$WORK/nolock/cache" timeout 60 nvim --headless \
    -c 'lua io.stdout:write("lazy loaded: " .. tostring(package.loaded["lazy"] ~= nil) .. "\n")' -c 'qa!' 2>&1)"
rc=$?
if [[ "$rc" -eq 0 && "$msg" == *"plugins not loaded"* && "$msg" == *"lazy loaded: false"* \
    && ! -e "$WORK/nolock/data/nvim/lazy/lazy.nvim" ]]; then
    echo "  ok - init.lua without a lazy.nvim pin: incomplete clone removed, error shown, no plugins, nvim still runs"
    PASS=$((PASS + 1))
else
    echo "  FAIL - init.lua without a lazy.nvim pin (rc=$rc): $msg"
    FAIL=$((FAIL + 1))
fi

echo "== cursor restore =="
# A state dir of its own, so the remembered positions (ShaDa) are neither
# read from nor written to the user's. The files live outside /tmp: the
# default 'shada' (r/tmp/) never remembers positions in files there.
export XDG_STATE_HOME="$WORK/state"
CURSOR_DIR="$(mktemp -d "${XDG_CACHE_HOME:-$HOME/.cache}/nvim-cursor-test.XXXXXX")"
trap 'rm -rf "$WORK" "$CURSOR_DIR"' EXIT
seq 1 10 > "$CURSOR_DIR/notes.txt"
seq 1 10 > "$CURSOR_DIR/COMMIT_EDITMSG"
for f in notes.txt COMMIT_EDITMSG; do
    PROBE_CURSOR_TO=5 probe "$CURSOR_DIR" "$f" "" >/dev/null
done
out="$(probe "$CURSOR_DIR" notes.txt "")"
expect "a file reopens where it was left" "$out" '.cursor_line == 5'
out="$(probe "$CURSOR_DIR" COMMIT_EDITMSG "")"
expect "a commit message always opens on line 1" "$out" '.cursor_line == 1'

echo ""
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
