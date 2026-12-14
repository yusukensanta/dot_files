#!/usr/bin/env bash
# platform.sh — OS / WSL detection shared by the scripts in this directory.
# Source it; do not execute it. Sets OS (uname -s) and IS_WSL (true|false),
# and defines win_cmd_exe/win_env_path/win_which for reaching Windows from WSL.
# shellcheck disable=SC2034  # variables here are consumed by the sourcing script

OS="$(uname -s)"
IS_WSL=false
if [[ "$OS" == "Linux" ]] && uname -r | grep -qi microsoft; then
    IS_WSL=true
fi

# win_cmd_exe: prints the path of Windows' cmd.exe for WSL interop. It is
# normally on PATH, but not when /etc/wsl.conf sets appendWindowsPath=false;
# then C:\Windows\System32\cmd.exe is found through wslpath, which knows the
# drive mount root. Fails when neither is there.
win_cmd_exe() {
    local cmd
    if cmd="$(command -v cmd.exe 2>/dev/null)"; then
        echo "$cmd"
        return 0
    fi
    command -v wslpath >/dev/null 2>&1 || return 1
    cmd="$(wslpath -u 'C:\Windows\System32\cmd.exe' 2>/dev/null)" || return 1
    [[ -x "$cmd" ]] || return 1
    echo "$cmd"
}

# win_env_path NAME: the WSL path of the Windows environment variable NAME
# (e.g. USERPROFILE), or nothing when there is no interop. Always returns 0.
win_env_path() {
    local cmd winpath
    cmd="$(win_cmd_exe)" || return 0
    winpath="$("$cmd" /C "echo %$1%" 2>/dev/null | tr -d '\r\n')"
    if [[ -n "$winpath" ]]; then
        wslpath "$winpath" 2>/dev/null || true
    fi
    return 0
}

# win_which NAME: the WSL path of the first NAME on the Windows PATH (what
# `where NAME` finds), or nothing. Always returns 0.
win_which() {
    local cmd winpath
    cmd="$(win_cmd_exe)" || return 0
    winpath="$("$cmd" /C "where $1" 2>/dev/null | head -n 1 | tr -d '\r\n')"
    if [[ -n "$winpath" ]]; then
        wslpath "$winpath" 2>/dev/null || true
    fi
    return 0
}
