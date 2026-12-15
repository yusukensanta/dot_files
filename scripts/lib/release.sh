#!/usr/bin/env bash
# release.sh — installs a pinned release binary into ~/.local/bin, for the
# tools the installers fetch outside a package manager (versions and
# checksums: pins.sh). Source it; do not execute it. No sudo, no piping a
# remote script into a shell: the asset is downloaded, its sha256 compared
# with the pinned one, and only then unpacked.

# release_platform: prints this machine's platform as pins.sh names it
# (linux_x64, linux_arm64, darwin_x64, darwin_arm64); fails on any other.
release_platform() {
    local os arch
    case "$(uname -s)" in
        Linux) os=linux ;;
        Darwin) os=darwin ;;
        *) return 1 ;;
    esac
    case "$(uname -m)" in
        x86_64 | amd64) arch=x64 ;;
        aarch64 | arm64) arch=arm64 ;;
        *) return 1 ;;
    esac
    echo "${os}_${arch}"
}

# rust_target_for PLATFORM: the Rust target triple of a release_platform
# name, as starship and sheldon name their assets (static musl on Linux).
rust_target_for() {
    case "$1" in
        linux_x64) echo x86_64-unknown-linux-musl ;;
        linux_arm64) echo aarch64-unknown-linux-musl ;;
        darwin_x64) echo x86_64-apple-darwin ;;
        darwin_arm64) echo aarch64-apple-darwin ;;
    esac
}

# macOS has shasum but no sha256sum (unless GNU coreutils is on PATH).
sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}

# install_release_binary NAME URL SHA256 MEMBER: downloads the .tar.gz at
# URL, refuses it unless its sha256 is SHA256, and installs the archive's
# MEMBER (path inside it) as ~/.local/bin/NAME. An empty SHA256 (no pinned
# asset for this platform) downloads nothing.
install_release_binary() {
    local name="$1" url="$2" want="$3" member="$4" work got status=0
    if [[ -z "$want" ]]; then
        echo "   no pinned $name release for this platform" >&2
        return 1
    fi
    work="$(mktemp -d)"
    if ! curl --proto '=https' -fsSL -o "$work/asset.tar.gz" "$url"; then
        echo "   could not download $url" >&2
        rm -rf "$work"
        return 1
    fi
    got="$(sha256_of "$work/asset.tar.gz")"
    if [[ "$got" != "$want" ]]; then
        echo "   $name checksum mismatch (expected $want, got $got); not installed" >&2
        status=1
    elif tar -xzf "$work/asset.tar.gz" -C "$work" "$member"; then
        mkdir -p "$HOME/.local/bin"
        mv -f "$work/$member" "$HOME/.local/bin/$name" && chmod 755 "$HOME/.local/bin/$name" || status=1
    else
        status=1
    fi
    rm -rf "$work"
    return "$status"
}
