#!/usr/bin/env bash
# Reports every pinned upstream dependency of this repo that has a newer
# upstream version, as a markdown table:
#   scripts/lib/pins.sh          NAME_VERSION=x.y.z  # github: owner/repo
#                                  (latest GitHub release)
#                                NAME_COMMIT=<sha>   # github: owner/repo
#                                  (default branch head)
#   .tmux.conf                   set -g @plugin 'owner/repo#tag' (highest
#                                  version tag; a plugin with no #tag is listed
#                                  as not pinned, tpm itself is skipped)
#   .config/nvim/lua/plugins/lsp.lua
#                                "github:mason-org/mason-registry@<tag>"
#                                  (latest release)
#   .config/sheldon/plugins.toml github = "owner/repo" + rev = "<sha>"
#                                  (default branch head)
#   .github/workflows/zsh-linux.yml
#                                ubuntu:NN.04@sha256:<digest> (the tag's
#                                  current multi-arch index on Docker Hub)
# GitHub Actions pins and .github/requirements-ci.txt are Dependabot's.
#
# The table goes to $GITHUB_STEP_SUMMARY when that is set (a workflow run),
# to standard output otherwise. Exit status: 0 all current, 1 something is
# outdated, 2 a pin could not be read or looked up (that wins over 1).
#
# GitHub is asked with `gh api` when gh is installed (it uses GH_TOKEN /
# GITHUB_TOKEN or its own login), otherwise with curl and $GITHUB_TOKEN, if
# set. Needs jq. CHECK_PINS_ROOT points it at another checkout (the tests).
#
# Run: scripts/check_pins.sh
set -uo pipefail

ROOT="${CHECK_PINS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

ROWS=""
N_OUTDATED=0
N_ERROR=0

# row NAME WHERE PINNED LATEST STATUS: one table row. STATUS is ok,
# outdated, not pinned or error: <why>.
row() {
    ROWS="${ROWS}| $1 | \`$2\` | $3 | $4 | $5 |"$'\n'
    case "$5" in
        outdated) N_OUTDATED=$((N_OUTDATED + 1)) ;;
        error*) N_ERROR=$((N_ERROR + 1)) ;;
    esac
}

# code TEXT: TEXT as inline code, a commit or digest cut to 12 characters.
code() {
    local v="$1"
    [[ -z "$v" ]] && { printf '%s' '-'; return; }
    case "$v" in
        sha256:*) v="${v:0:19}" ;;
        *) [[ "$v" =~ ^[0-9a-f]{40}$ ]] && v="${v:0:12}" ;;
    esac
    printf '`%s`' "$v"
}

# compare NAME WHERE PINNED LATEST: an ok or outdated row (an error row when
# LATEST is empty: the lookup failed).
compare() {
    if [[ -z "$4" ]]; then
        row "$1" "$2" "$(code "$3")" "-" "error: lookup failed"
    elif [[ "${3#v}" == "${4#v}" ]]; then
        row "$1" "$2" "$(code "$3")" "$(code "$4")" "ok"
    else
        row "$1" "$2" "$(code "$3")" "$(code "$4")" "outdated"
    fi
}

# github_api PATH: GET https://api.github.com/PATH, the body on stdout.
github_api() {
    if command -v gh >/dev/null 2>&1; then
        gh api "$1" 2>/dev/null
        return
    fi
    local auth=()
    [[ -n "${GITHUB_TOKEN:-}" ]] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
    curl -fsSL ${auth[@]+"${auth[@]}"} -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/$1" 2>/dev/null
}

latest_release() { github_api "repos/$1/releases/latest" | jq -r '.tag_name // empty' 2>/dev/null; }
head_commit() { github_api "repos/$1/commits/HEAD" | jq -r '.sha // empty' 2>/dev/null; }

# latest_tag REPO: the highest vX.Y.Z (or X.Y.Z) tag; for repos that tag
# releases without publishing GitHub releases (the tmux plugins).
latest_tag() {
    github_api "repos/$1/tags?per_page=100" | jq -r '.[].name' 2>/dev/null \
        | grep -E '^v?[0-9]+(\.[0-9]+)*$' \
        | awk '{ v = $0; sub(/^v/, "", v); n = split(v, p, "."); printf "%08d.%08d.%08d\t%s\n", p[1], (n > 1 ? p[2] : 0), (n > 2 ? p[3] : 0), $0 }' \
        | sort | tail -1 | cut -f2
}

# image_digest IMAGE TAG: the digest Docker Hub serves for IMAGE:TAG now (the
# multi-arch index, as `docker buildx imagetools inspect` shows it).
image_digest() {
    local repo="$1" token
    [[ "$repo" == */* ]] || repo="library/$repo"
    token="$(curl -fsSL "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$repo:pull" 2>/dev/null \
        | jq -r '.token // empty' 2>/dev/null)"
    [[ -n "$token" ]] || return 1
    curl -fsSI -H "Authorization: Bearer $token" \
        -H 'Accept: application/vnd.oci.image.index.v1+json' \
        -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' \
        "https://registry-1.docker.io/v2/$repo/manifests/$2" 2>/dev/null \
        | tr -d '\r' | awk -F': ' 'tolower($1) == "docker-content-digest" { print $2 }'
}

# missing FILE: an error row when FILE (relative to ROOT) does not exist.
missing() {
    [[ -f "$ROOT/$1" ]] && return 1
    row "$1" "$1" "-" "-" "error: file not found"
    return 0
}

check_pins_sh() {
    local f=scripts/lib/pins.sh line name value repo
    missing "$f" && return
    while IFS= read -r line; do
        [[ "$line" =~ ^([A-Z0-9_]+_(VERSION|COMMIT))=([^[:space:]#]*) ]] || continue
        name="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[3]}"
        value="${value//\"/}"
        value="${value//\'/}"
        if [[ "$line" =~ \#[[:space:]]*github:[[:space:]]*([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+) ]]; then
            repo="${BASH_REMATCH[1]}"
        else
            row "$name" "$f" "$(code "$value")" "-" "error: no '# github: owner/repo' comment"
            continue
        fi
        case "$name" in
            *_VERSION) compare "$name ($repo)" "$f" "$value" "$(latest_release "$repo")" ;;
            *_COMMIT) compare "$name ($repo)" "$f" "$value" "$(head_commit "$repo")" ;;
        esac
    done < "$ROOT/$f"
}

check_tmux() {
    local f=.tmux.conf spec repo tag
    missing "$f" && return
    while IFS= read -r spec; do
        repo="${spec%%#*}"
        [[ "$repo" == tmux-plugins/tpm ]] && continue
        # A plugin pinned by commit in pins.sh (installed at that commit by
        # install_libraries.sh) has its own row there.
        if [[ "$spec" != *#* ]] && grep -Eq "#[[:space:]]*github:[[:space:]]*${repo}[[:space:]]*$" "$ROOT/scripts/lib/pins.sh" 2>/dev/null; then
            continue
        fi
        if [[ "$spec" != *#* ]]; then
            row "$repo" "$f" "-" "-" "not pinned"
            continue
        fi
        tag="${spec#*#}"
        compare "$repo" "$f" "$tag" "$(latest_tag "$repo")"
    done < <(sed -n "s/^[[:space:]]*set[[:space:]]*-g[[:space:]]*@plugin[[:space:]]*['\"]\([^'\"]*\)['\"].*/\1/p" "$ROOT/$f")
}

check_mason() {
    local f=.config/nvim/lua/plugins/lsp.lua pins count tag
    missing "$f" && return
    pins="$(grep -o 'github:mason-org/mason-registry@[^"'\'']*' "$ROOT/$f")"
    count="$(printf '%s' "$pins" | grep -c . || true)"
    if [[ "$count" != 1 ]]; then
        row "mason-registry" "$f" "-" "-" "error: expected one pinned registry line, found $count"
        return
    fi
    tag="${pins#*@}"
    compare "mason-org/mason-registry" "$f" "$tag" "$(latest_release mason-org/mason-registry)"
}

check_sheldon() {
    local f=.config/sheldon/plugins.toml line repo="" rev
    missing "$f" && return
    while IFS= read -r line; do
        if [[ "$line" =~ ^\[ ]]; then
            repo=""
        elif [[ "$line" =~ ^github[[:space:]]*=[[:space:]]*\"([^\"]+)\" ]]; then
            repo="${BASH_REMATCH[1]}"
        elif [[ "$line" =~ ^rev[[:space:]]*=[[:space:]]*\"([^\"]+)\" && -n "$repo" ]]; then
            rev="${BASH_REMATCH[1]}"
            compare "$repo" "$f" "$rev" "$(head_commit "$repo")"
            repo=""
        fi
    done < "$ROOT/$f"
}

check_images() {
    local f=.github/workflows/zsh-linux.yml ref image tag digest found=false
    missing "$f" && return
    while IFS= read -r ref; do
        found=true
        image="${ref%%:*}"
        tag="${ref#*:}"; tag="${tag%%@*}"
        digest="${ref#*@}"
        compare "$image:$tag" "$f" "$digest" "$(image_digest "$image" "$tag")"
    done < <(grep -oE '[a-z0-9./-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}' "$ROOT/$f")
    $found || row "container images" "$f" "-" "-" "error: no image pinned by digest"
}

main() {
    if ! command -v jq >/dev/null 2>&1; then
        echo "check_pins.sh: jq is required" >&2
        exit 2
    fi
    check_pins_sh
    check_tmux
    check_mason
    check_sheldon
    check_images

    local out="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
    {
        echo "## Pinned dependencies"
        echo
        echo "| Pin | Where | Pinned | Latest | Status |"
        echo "|---|---|---|---|---|"
        printf '%s' "$ROWS"
        echo
        echo "$N_OUTDATED outdated, $N_ERROR could not be checked."
    } >> "$out"
    echo "check_pins.sh: $N_OUTDATED outdated, $N_ERROR could not be checked" >&2
    if (( N_ERROR > 0 )); then exit 2; fi
    if (( N_OUTDATED > 0 )); then exit 1; fi
    exit 0
}

main "$@"
