#!/usr/bin/env bash
# Tests for scripts/check_pins.sh against a fixture checkout, with gh and
# curl stubbed (GitHub API answers and Docker Hub digests come from fixture
# files), so nothing goes over the network.
#
# Run: scripts/tests/test_check_pins.sh
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$(cd "$TESTS_DIR/.." && pwd)/check_pins.sh"
REAL_BASH="$(command -v bash)"

PASS=0
FAIL=0
ok() { echo "  ok - $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL - $1"; FAIL=$((FAIL + 1)); }

if ! command -v jq >/dev/null 2>&1; then
    echo "jq is not installed; check_pins.sh needs it" >&2
    exit 1
fi

SHA_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
SHA_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
DIG_A=sha256:1111111111111111111111111111111111111111111111111111111111111111
DIG_B=sha256:2222222222222222222222222222222222222222222222222222222222222222

# api PATH BODY: the stubbed GitHub API answers BODY for PATH.
api() { printf '%s\n' "$2" > "$W/api/$(printf '%s' "$1" | tr '/?' '__')"; }

# setup: a fresh $W with
#   W/root   a checkout with one pin of every kind, all current
#   W/api    the stubbed GitHub API's answers (see api); W/digest_<tag> Docker Hub's
#   W/bin    gh and curl stubs (each logs its arguments to W/calls), plus
#            links to the real tools the script needs
#   W/nogh   the same without gh
setup() {
    W="$(mktemp -d "${TMPDIR:-/tmp}/check_pins.XXXXXX")" && [[ -d "$W" ]] || { echo "mktemp failed" >&2; exit 1; }
    local r="$W/root" t
    mkdir -p "$r/scripts/lib" "$r/.config/nvim/lua/plugins" "$r/.config/sheldon" "$r/.github/workflows" \
        "$W/api" "$W/bin" "$W/nogh"
    cat > "$r/scripts/lib/pins.sh" <<EOF
# pins
GITLEAKS_VERSION=8.30.1  # github: gitleaks/gitleaks
gitleaks_sha256_for() {
    case "\$1" in linux_x64) echo abc ;; esac
}
STARSHIP_VERSION="1.2.3"  # github: starship/starship
TPM_COMMIT=$SHA_A  # github: tmux-plugins/tpm
EOF
    cat > "$r/.tmux.conf" <<'EOF'
set -g @plugin 'tmux-plugins/tpm'
set -g @plugin 'tmux-plugins/tmux-resurrect#v4.0.0'
set -g @plugin 'tmux-plugins/tmux-continuum'
EOF
    printf '  registries = { "github:mason-org/mason-registry@2026-12-15-a" },\n' > "$r/.config/nvim/lua/plugins/lsp.lua"
    cat > "$r/.config/sheldon/plugins.toml" <<EOF
[plugins.zsh-defer]
github = "romkatv/zsh-defer"
rev = "$SHA_A"

[plugins.unpinned]
github = "someone/unpinned"

[plugins.local]
local = "~/x"
EOF
    cat > "$r/.github/workflows/zsh-linux.yml" <<EOF
        image:
          - ubuntu:22.04@$DIG_A
          - ubuntu:24.04@$DIG_A
EOF
    api repos/gitleaks/gitleaks/releases/latest '{"tag_name":"v8.30.1"}'
    api repos/starship/starship/releases/latest '{"tag_name":"v1.2.3"}'
    api repos/tmux-plugins/tpm/commits/HEAD "{\"sha\":\"$SHA_A\"}"
    api 'repos/tmux-plugins/tmux-resurrect/tags?per_page=100' '[{"name":"v2.10.0"},{"name":"v4.0.0"},{"name":"v3.0.0"},{"name":"nightly"},{"name":"v2.9.0"}]'
    api repos/mason-org/mason-registry/releases/latest '{"tag_name":"2026-12-15-a"}'
    api repos/romkatv/zsh-defer/commits/HEAD "{\"sha\":\"$SHA_A\"}"
    echo "$DIG_A" > "$W/digest_22.04"
    echo "$DIG_A" > "$W/digest_24.04"
    # gh api PATH; curl [-H HEADER]... URL (api.github.com, auth.docker.io or registry-1.docker.io)
    cat > "$W/bin/gh" <<EOF
#!/bin/sh
echo "gh \$*" >> "$W/calls"
[ "\$1" = api ] || exit 1
f="$W/api/\$(printf '%s' "\$2" | tr '/?' '__')"
[ -f "\$f" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
cat "\$f"
EOF
    cat > "$W/bin/curl" <<EOF
#!/bin/sh
echo "curl \$*" >> "$W/calls"
for a in "\$@"; do url="\$a"; done
case "\$url" in
    https://api.github.com/*)
        f="$W/api/\$(printf '%s' "\${url#https://api.github.com/}" | tr '/?' '__')"
        [ -f "\$f" ] || exit 22
        cat "\$f" ;;
    https://auth.docker.io/*) echo '{"token":"t"}' ;;
    https://registry-1.docker.io/v2/library/ubuntu/manifests/*)
        f="$W/digest_\${url##*/}"
        [ -f "\$f" ] || exit 22
        printf 'HTTP/1.1 200 OK\r\ndocker-content-digest: %s\r\n\r\n' "\$(cat "\$f")" ;;
    *) exit 22 ;;
esac
EOF
    chmod +x "$W/bin/gh" "$W/bin/curl"
    cp "$W/bin/curl" "$W/nogh/curl"
    for t in bash jq awk sed grep sort tail cut tr head cat dirname env; do
        ln -s "$(command -v "$t")" "$W/bin/$t"
        ln -s "$(command -v "$t")" "$W/nogh/$t"
    done
    : > "$W/calls"
}
teardown() { rm -rf "$W"; }

# run [VAR=VALUE]...: runs the script on W/root with W/bin as the whole
# PATH; sets OUT (stdout and stderr) and RC.
run() {
    OUT="$(env -i HOME="$W" PATH="$W/bin" CHECK_PINS_ROOT="$W/root" "$@" "$REAL_BASH" "$SCRIPT" 2>&1)"
    RC=$?
}

# has TEXT...: true when OUT has each TEXT as a line fragment.
has() {
    local t
    for t in "$@"; do
        [[ "$OUT" == *"$t"* ]] || { echo "    missing: $t"; return 1; }
    done
}

test_all_current() {
    local desc="every pin current: exit 0, a table row per pin, not-pinned plugins listed, tpm's own @plugin and unpinned sheldon plugins skipped"
    setup; local good=true
    run
    [[ "$RC" == 0 ]] || { good=false; echo "    exit $RC"; }
    has "| GITLEAKS_VERSION (gitleaks/gitleaks) | \`scripts/lib/pins.sh\` | \`8.30.1\` | \`v8.30.1\` | ok |" \
        "| STARSHIP_VERSION (starship/starship) |" "| TPM_COMMIT (tmux-plugins/tpm) | \`scripts/lib/pins.sh\` | \`aaaaaaaaaaaa\` |" \
        "| tmux-plugins/tmux-resurrect | \`.tmux.conf\` | \`v4.0.0\` | \`v4.0.0\` | ok |" \
        "| tmux-plugins/tmux-continuum | \`.tmux.conf\` | - | - | not pinned |" \
        "| mason-org/mason-registry |" "| romkatv/zsh-defer |" "| ubuntu:22.04 |" "| ubuntu:24.04 |" \
        "0 outdated, 0 could not be checked." || good=false
    [[ "$OUT" != *"| tmux-plugins/tpm |"* && "$OUT" != *someone/unpinned* && "$OUT" != *sha256_for* ]] || { good=false; echo "    extra rows: $OUT"; }
    [[ "$(grep -c '| ok |' <<< "$OUT")" == 8 ]] || { good=false; echo "    expected 8 ok rows: $OUT"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_outdated() {
    local desc="each kind of pin is reported outdated when upstream moved (release, commit, highest version tag, registry, sheldon rev, image digest): exit 1"
    setup; local good=true
    api repos/gitleaks/gitleaks/releases/latest '{"tag_name":"v8.31.0"}'
    api repos/tmux-plugins/tpm/commits/HEAD "{\"sha\":\"$SHA_B\"}"
    api 'repos/tmux-plugins/tmux-resurrect/tags?per_page=100' '[{"name":"v4.0.0"},{"name":"v4.10.0"},{"name":"v4.9.0"}]'
    api repos/mason-org/mason-registry/releases/latest '{"tag_name":"2026-12-20-b"}'
    api repos/romkatv/zsh-defer/commits/HEAD "{\"sha\":\"$SHA_B\"}"
    echo "$DIG_B" > "$W/digest_24.04"
    run
    [[ "$RC" == 1 ]] || { good=false; echo "    exit $RC"; }
    has "| \`8.30.1\` | \`v8.31.0\` | outdated |" "| \`aaaaaaaaaaaa\` | \`bbbbbbbbbbbb\` | outdated |" \
        "| \`v4.0.0\` | \`v4.10.0\` | outdated |" "| \`2026-12-15-a\` | \`2026-12-20-b\` | outdated |" \
        "| ubuntu:24.04 | \`.github/workflows/zsh-linux.yml\` | \`sha256:111111111111\` | \`sha256:222222222222\` | outdated |" \
        "| ubuntu:22.04 | \`.github/workflows/zsh-linux.yml\` | \`sha256:111111111111\` | \`sha256:111111111111\` | ok |" \
        "6 outdated, 0 could not be checked." || good=false
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_lookup_errors() {
    local desc="a failed lookup, a pin without its '# github:' comment, a missing file or registry line: an error row each, exit 2 (over 1)"
    setup; local good=true
    rm "$W/api/repos_starship_starship_releases_latest"
    printf 'FZF_VERSION=0.1.0\n' >> "$W/root/scripts/lib/pins.sh"
    rm "$W/root/.config/sheldon/plugins.toml"
    : > "$W/root/.config/nvim/lua/plugins/lsp.lua"
    api repos/gitleaks/gitleaks/releases/latest '{"tag_name":"v9.0.0"}'
    run
    [[ "$RC" == 2 ]] || { good=false; echo "    exit $RC"; }
    has "| STARSHIP_VERSION (starship/starship) | \`scripts/lib/pins.sh\` | \`1.2.3\` | - | error: lookup failed |" \
        "| FZF_VERSION | \`scripts/lib/pins.sh\` | \`0.1.0\` | - | error: no '# github: owner/repo' comment |" \
        "| .config/sheldon/plugins.toml | \`.config/sheldon/plugins.toml\` | - | - | error: file not found |" \
        "error: expected one pinned registry line, found 0" "| outdated |" "1 outdated, 4 could not be checked." || good=false
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_step_summary() {
    local desc="with GITHUB_STEP_SUMMARY set the table is appended there, not printed; a one-line count goes to stderr"
    setup; local good=true
    echo "before" > "$W/summary.md"
    run GITHUB_STEP_SUMMARY="$W/summary.md"
    [[ "$RC" == 0 ]] || { good=false; echo "    exit $RC"; }
    [[ "$OUT" != *"| Pin |"* && "$OUT" == *"check_pins.sh: 0 outdated, 0 could not be checked"* ]] || { good=false; echo "    output: $OUT"; }
    [[ "$(head -1 "$W/summary.md")" == before ]] && grep -q '^| tmux-plugins/tmux-resurrect |' "$W/summary.md" \
        || { good=false; echo "    summary: $(cat "$W/summary.md")"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_curl_without_gh() {
    local desc="without gh, GitHub is asked with curl, with \$GITHUB_TOKEN as a bearer token when set"
    setup; local good=true
    OUT="$(env -i HOME="$W" PATH="$W/nogh" CHECK_PINS_ROOT="$W/root" GITHUB_TOKEN=tok123 "$REAL_BASH" "$SCRIPT" 2>&1)"; RC=$?
    [[ "$RC" == 0 ]] || { good=false; echo "    exit $RC: $OUT"; }
    grep -q '^curl .*Authorization: Bearer tok123.*https://api.github.com/repos/gitleaks/gitleaks/releases/latest$' "$W/calls" \
        || { good=false; echo "    calls: $(cat "$W/calls")"; }
    ! grep -q '^gh ' "$W/calls" || { good=false; echo "    gh was called"; }
    : > "$W/calls"
    OUT="$(env -i HOME="$W" PATH="$W/nogh" CHECK_PINS_ROOT="$W/root" "$REAL_BASH" "$SCRIPT" 2>&1)"; RC=$?
    [[ "$RC" == 0 ]] && ! grep -q 'Authorization.*api\.github\.com' "$W/calls" || { good=false; echo "    without a token: exit $RC, calls: $(cat "$W/calls")"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_real_files_parse() {
    local desc="the repo's own pin files parse: every pin is found and none is malformed (lookups stubbed to fail)"
    setup; local good=true root
    root="$(cd "$TESTS_DIR/../.." && pwd)"
    OUT="$(env -i HOME="$W" PATH="$W/bin" CHECK_PINS_ROOT="$root" "$REAL_BASH" "$SCRIPT" 2>&1)"; RC=$?
    # every lookup fails (no fixture answers for them), so every pin is an error row of that kind only
    [[ "$OUT" != *"error: no '# github"* && "$OUT" != *"file not found"* && "$OUT" != *"expected one pinned"* && "$OUT" != *"no image pinned"* ]] \
        || { good=false; echo "    $(grep -E 'error: (no|file|expected)' <<< "$OUT")"; }
    has "GITLEAKS_VERSION (gitleaks/gitleaks)" "TPM_COMMIT (tmux-plugins/tpm)" "| tmux-plugins/tmux-resurrect |" \
        "| mason-org/mason-registry |" "| romkatv/zsh-defer |" "| ubuntu:22.04 |" || good=false
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

test_tmux_plugin_pinned_in_pins_sh() {
    local desc="a tmux plugin with no #ref but a *_COMMIT pin in pins.sh is checked there, not listed as not pinned"
    setup; local good=true
    printf 'CONTINUUM_COMMIT=%s  # github: tmux-plugins/tmux-continuum\n' "$SHA_A" >> "$W/root/scripts/lib/pins.sh"
    api repos/tmux-plugins/tmux-continuum/commits/HEAD "{\"sha\":\"$SHA_A\"}"
    run
    [[ "$RC" == 0 ]] || { good=false; echo "    exit $RC"; }
    has "| CONTINUUM_COMMIT (tmux-plugins/tmux-continuum) | \`scripts/lib/pins.sh\` |" || good=false
    [[ "$OUT" != *"| tmux-plugins/tmux-continuum | \`.tmux.conf\` | - | - | not pinned |"* ]] || { good=false; echo "    still listed as not pinned"; }
    teardown
    if $good; then ok "$desc"; else fail "$desc"; fi
}

echo "== check_pins.sh =="
test_all_current
test_tmux_plugin_pinned_in_pins_sh
test_outdated
test_lookup_errors
test_step_summary
test_curl_without_gh
test_real_files_parse

echo ""
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
