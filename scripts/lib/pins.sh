#!/usr/bin/env bash
# pins.sh — the pinned versions and checksums of every tool the installers
# download outside a package manager. Source it; do not execute it.
# scripts/check_pins.sh reads this file to report pins that upstream has
# moved past: keep one assignment per line, each with its "# github:" source.
#
# To bump a tool: change its version, then every checksum of that tool, taken
# from the release's published checksum file (starship: the .sha256 next to
# each asset; fzf: fzf_<version>_checksums.txt; mise: SHASUMS256.txt;
# gitleaks: gitleaks_<version>_checksums.txt; sheldon publishes none, use the
# sha256 digest GitHub shows for the asset) AND from hashing the downloaded
# asset yourself; the two must agree. Platforms: linux_x64 linux_arm64
# darwin_x64 darwin_arm64 (Linux assets are the static musl builds where
# upstream has them). A platform with no upstream asset prints nothing.
# shellcheck disable=SC2034  # variables here are consumed by the sourcing script

GITLEAKS_VERSION=8.30.1  # github: gitleaks/gitleaks
STARSHIP_VERSION=1.28.0  # github: starship/starship
SHELDON_VERSION=0.8.6  # github: rossmacarthur/sheldon
FZF_VERSION=0.76.0  # github: junegunn/fzf
MISE_VERSION=2026.12.9  # github: jdx/mise
TPM_COMMIT=e261deb1b47614eed3400089ce7197dc68acc4eb  # github: tmux-plugins/tpm
# A commit, not a tag: the only tag (v3.1.0, 2015) predates fixes .tmux.conf
# needs, and TPM's '#ref' (git clone -b) cannot name a commit.
CONTINUUM_COMMIT=0698e8f4b17d6454c71bf5212895ec055c578da0  # github: tmux-plugins/tmux-continuum

gitleaks_sha256_for() {
    case "$1" in
        linux_x64) echo 551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb ;;
        linux_arm64) echo e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080 ;;
        darwin_x64) echo dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709 ;;
        darwin_arm64) echo b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5 ;;
    esac
}

starship_sha256_for() {
    case "$1" in
        linux_x64) echo fbb1a6b10f148b0cc7a174601430d0f29b80df2a115f2ab2cfc3b1c744df0e04 ;;
        linux_arm64) echo d29296faadd11db877086492dca0a3e8bb042ddaf9c3501323102a35ea20a499 ;;
        darwin_x64) echo bd4eca9c15938f848002e8c87b33d5a6eb15d4126e20049482bbd1186623a55c ;;
        darwin_arm64) echo 216b41285a4e07ba8029ecc3e084f7c695186c274f4ae157d8787de25d93498e ;;
    esac
}

# No darwin_x64: sheldon publishes no Intel macOS build (Homebrew or cargo there).
sheldon_sha256_for() {
    case "$1" in
        linux_x64) echo 1903adbede5fbcac3037e21c8a0cee203f71192419408a44900028136e1b96e5 ;;
        linux_arm64) echo 166a334defa72bef306ca95a61eb2f2cf766beb55c8bb837be3188b21e401582 ;;
        darwin_arm64) echo 81ea2bbbebcd97418a88a1420512d145730888709c3672262a7db940ee3738f3 ;;
    esac
}

fzf_sha256_for() {
    case "$1" in
        linux_x64) echo 7eb7b8db41cd3d996979cc816e79221613aa841ab895943b4156fca44177d4a5 ;;
        linux_arm64) echo 1c392676742a34bbadbfd8d8b5223836016a6da9afdc35e6785e32d57d5e85b4 ;;
        darwin_x64) echo bd9bda839b8c317845f3e1175cf061ec5c2ddf20a29211b3785a866538814bba ;;
        darwin_arm64) echo f081dc20c9f255b9ad1d4258f4b0cbb62a394783047202c0782f9c1497de1b0a ;;
    esac
}

mise_sha256_for() {
    case "$1" in
        linux_x64) echo 1ecf29db3e9d972e4b4a8871029c180c7c53b674d76bc2f8aa27961d059559b0 ;;
        linux_arm64) echo 17c6a007627a0265b924368d52377bea1709a31dc9d623f19a85c2ccb10e882a ;;
        darwin_x64) echo 1cf8b35379253eb3cc9a2a9f1d101674172e19baacbd9d9891ee3adb1b3410f2 ;;
        darwin_arm64) echo e0a31271438508c2de0fa2318ee1005cc0f0ecefd2be02b294fd18d8f1e99986 ;;
    esac
}
