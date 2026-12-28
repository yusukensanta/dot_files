#!/usr/bin/env zsh
# ~/.config/zsh/45-prompt-session.zsh
# AWS and gcloud session segments of the prompt.
#
# starship only prints $DOTFILES_AWS_SESSION / $DOTFILES_GCLOUD_SESSION
# (env_var modules in starship.toml). They are set here, before each prompt,
# from the cache files that ~/.config/starship/{aws,gcloud}_session.sh write.
#
# Not starship [custom] modules: those start a process per segment per
# prompt, and wait for it. When the machine is slow to start processes, even
# a script that only prints one character passes command_timeout, and starship
# prints "[WARN] ... timed out" and drops the segment. Reading a file with
# $(<file) starts no process, so there is nothing to wait for.
#
# No load-order dependency: the hook only has to run before the prompt is
# expanded, and zsh runs every precmd hook before that.

zmodload -F zsh/stat b:zstat
zmodload zsh/datetime
autoload -Uz add-zsh-hook

# $1=cache file $2=script that refreshes it -> $REPLY is the text to show.
# A cache older than 5 seconds (CACHE_TTL in the scripts) is shown as it is
# and refreshed in the background, for the next prompt.
_dotfiles_session_segment() {
    # zsh lowers a background job's priority by default, and prints an error
    # over the prompt where that is not permitted.
    setopt local_options no_bg_nice
    local cache=$1 script=$2
    local -a mtime
    REPLY=' …'
    if zstat -A mtime +mtime -- "$cache" 2>/dev/null; then
        REPLY=$(<"$cache")
        (( EPOCHSECONDS - mtime[1] > 5 )) || return 0
    fi
    if [[ -x "$script" ]]; then
        # &! : not waited for, and no job-control messages.
        "$script" </dev/null &>/dev/null &!
    fi
}

# $1=AWS profile -> $REPLY is its cache file name, the one aws_session.sh
# uses. LC_ALL=C there and here: in other locales bash and zsh disagree on
# whether A-Z includes accented letters.
_dotfiles_aws_cache_name() {
    local LC_ALL=C
    REPLY="aws-${1//[^A-Za-z0-9_.-]/_}.cache"
}

_dotfiles_session_precmd() {
    local cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/starship-session"
    local script_dir="${XDG_CONFIG_HOME:-$HOME/.config}/starship"
    local profile= REPLY
    # Only exported variables: aws and aws_session.sh do not see the others.
    [[ ${(t)AWS_DEFAULT_PROFILE} == *export* ]] && profile=$AWS_DEFAULT_PROFILE
    [[ ${(t)AWS_PROFILE} == *export* && -n "$AWS_PROFILE" ]] && profile=$AWS_PROFILE

    if [[ -n "$profile" ]]; then
        _dotfiles_aws_cache_name "$profile"
        _dotfiles_session_segment "$cache_dir/$REPLY" "$script_dir/aws_session.sh"
        export DOTFILES_AWS_SESSION="$REPLY"
    else
        export DOTFILES_AWS_SESSION=' no profile'
    fi

    if [[ -d "$HOME/.config/gcloud" ]]; then
        _dotfiles_session_segment "$cache_dir/gcloud.cache" "$script_dir/gcloud_session.sh"
        export DOTFILES_GCLOUD_SESSION="$REPLY"
    else
        unset DOTFILES_GCLOUD_SESSION
    fi
}

if command -v starship &> /dev/null; then
    add-zsh-hook precmd _dotfiles_session_precmd
fi
