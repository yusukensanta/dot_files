#!/usr/bin/env zsh
# scripts/tests/test_prompt_session.zsh
#
# Tests the prompt's AWS/gcloud session segments: 45-prompt-session.zsh on
# its own (session scripts stubbed), then the text starship renders with the
# repo's starship.toml. Run by test_zsh_startup.sh; needs starship on PATH.
#
# Usage: zsh -f test_prompt_session.zsh <repo .config directory>
config=${1:A}
work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT
zmodload zsh/datetime

failed=0
check() { # $1=description $2=got $3=want (pattern)
    if [[ "$2" == ${~3} ]]; then print -r -- "PASS: $1"
    else print -r -- "FAIL: $1 (got ${(qqqq)2}, want $3)"; failed=1; fi
}

export HOME="$work/home" XDG_CACHE_HOME="$work/cache" XDG_CONFIG_HOME="$work/config"
cache="$XDG_CACHE_HOME/starship-session"
mkdir -p "$HOME" "$cache" "$XDG_CONFIG_HOME/starship"
unset AWS_PROFILE AWS_DEFAULT_PROFILE DOTFILES_AWS_SESSION DOTFILES_GCLOUD_SESSION

# Stubs that record the call, then hang: far longer than command_timeout.
for name in aws gcloud; do
    print -r -- "#!/bin/sh
echo run >> '$work/$name.calls'
sleep 3" > "$XDG_CONFIG_HOME/starship/${name}_session.sh"
    chmod +x "$XDG_CONFIG_HOME/starship/${name}_session.sh"
done
# Waits for the background stub to record its call.
wait_calls() { repeat 50; do [[ -s "$work/$1.calls" ]] && return; sleep 0.1; done }

source "$config/zsh/45-prompt-session.zsh"
check "the hook is registered" "${precmd_functions[(r)_dotfiles_session_precmd]}" _dotfiles_session_precmd

_dotfiles_session_precmd
check "no AWS profile" "$DOTFILES_AWS_SESSION" " no profile"
check "gcloud never set up: no segment" "${DOTFILES_GCLOUD_SESSION-unset}" unset

# Cold cache, hanging scripts: a placeholder, at once.
export AWS_PROFILE='team/dev x'
mkdir -p "$HOME/.config/gcloud"
start=$EPOCHREALTIME
_dotfiles_session_precmd
elapsed=${$(( (EPOCHREALTIME - start) * 1000 ))%.*}
check "cold cache: AWS placeholder" "$DOTFILES_AWS_SESSION" " …"
check "cold cache: gcloud placeholder" "$DOTFILES_GCLOUD_SESSION" " …"
(( elapsed < 1000 )) && slow=no || slow="yes, ${elapsed}ms"
check "cold cache: hanging session scripts are not waited for" "$slow" no
wait_calls aws; wait_calls gcloud
check "cold cache: AWS refresh started" "$(<$work/aws.calls)" run
check "cold cache: gcloud refresh started" "$(<$work/gcloud.calls)" run

# Fresh cache: its text is shown and nothing is started.
rm -f "$work"/*.calls
print -rn -- " dev 3H 25m" > "$cache/aws-team_dev_x.cache"
print -rn -- " proj 0H 59m" > "$cache/gcloud.cache"
_dotfiles_session_precmd
sleep 0.3
check "fresh cache: AWS text" "$DOTFILES_AWS_SESSION" " dev 3H 25m"
check "fresh cache: gcloud text" "$DOTFILES_GCLOUD_SESSION" " proj 0H 59m"
calls=("$work"/*.calls(N))
check "fresh cache: no process started" "$#calls" 0

# Stale cache: the old text is still shown, and a refresh starts.
touch -t 202001010000 "$cache/aws-team_dev_x.cache"
_dotfiles_session_precmd
check "stale cache: old text is still shown" "$DOTFILES_AWS_SESSION" " dev 3H 25m"
wait_calls aws
check "stale cache: refresh started" "$(<$work/aws.calls)" run

# The cache file name must be the one the real script writes, also for
# accented letters in a UTF-8 locale.
for AWS_PROFILE in 'team/dev x' 'dév'; do
    for LC_ALL in C en_US.UTF-8; do
        export LC_ALL
        rm -f "$cache"/aws-*.cache(N)
        "$config/starship/aws_session.sh" >/dev/null
        repeat 50; do written=("$cache"/aws-*.cache(N)); (( $#written )) && break; sleep 0.1; done
        _dotfiles_session_precmd
        check "reads the cache file aws_session.sh writes ($AWS_PROFILE, $LC_ALL)" \
            "$DOTFILES_AWS_SESSION" " $AWS_PROFILE: no session"
    done
done
unset LC_ALL

# Not exported: aws does not see it either.
typeset +x AWS_PROFILE
_dotfiles_session_precmd
check "an AWS_PROFILE that is not exported counts as no profile" "$DOTFILES_AWS_SESSION" " no profile"
export AWS_DEFAULT_PROFILE=dev
print -rn -- " dev 1H 0m" > "$cache/aws-dev.cache"
_dotfiles_session_precmd
check "AWS_DEFAULT_PROFILE is used without AWS_PROFILE" "$DOTFILES_AWS_SESSION" " dev 1H 0m"

# What starship renders. A [custom] module would start a process again.
custom=$(grep -cE '^\[custom|\{custom\.' "$config/starship.toml")
check "starship.toml has no [custom] module" "$custom" 0
render() { STARSHIP_CONFIG="$config/starship.toml" STARSHIP_SHELL= starship prompt 2>&1 | sed $'s/\e\\[[0-9;]*m//g' }
cd "$HOME"
export DOTFILES_AWS_SESSION=" dev 3H 25m" DOTFILES_GCLOUD_SESSION=" proj 0H 59m"
check "starship renders both segments" "$(render)" "* dev 3H 25m │ proj 0H 59m*"
unset DOTFILES_GCLOUD_SESSION
check "the separator stays without gcloud" "$(render)" "* dev 3H 25m │*"

exit $failed
