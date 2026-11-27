#!/usr/bin/env bash
# bash completion for tools/deploy.sh and autoupgrade-deploy
#
# Load it from ~/.bashrc:
#     . ~/git/EvTheFuture/AutoUpdate/tools/deploy-completion.bash
# or link it where bash-completion loads it on demand:
#     ln -s "$PWD/tools/deploy-completion.bash" \
#         ~/.local/share/bash-completion/completions/deploy.sh
#
# Completes the options (read from "deploy.sh --help", so new ones come
# along), host names from the hosts file and the deployment log, the --run
# options, --route, --exclude, the settings after --set, the secrets after
# --secret and --ask-secret, and files after --config and --secrets.

# The checkout of the deploy.sh being completed
_deploy_top() {
    local cmd=${COMP_WORDS[0]}
    cmd=${cmd/#\~/$HOME}

    if [[ $cmd != */* ]]; then
        cmd=$(type -P "$cmd")
    fi

    if [[ -z $cmd ]]; then
        return 0
    fi

    cmd=$(cd "$(dirname "$cmd")/.." 2>/dev/null && pwd)

    # autoupgrade-deploy: the copy tools/install-client.sh installed
    if [[ -f $cmd/share/autoupgrade/tools/deploy.sh ]]; then
        cmd=$cmd/share/autoupgrade
    fi

    printf '%s\n' "$cmd"
}

# _deploy_dir TOP conf|state - where deploy.sh keeps the hosts file or the
# caches: the user's own directory, or hosts/ of a checkout that has it
# while the user has no hosts file
_deploy_dir() {
    local conf=${XDG_CONFIG_HOME:-$HOME/.config}/autoupgrade
    local state=${XDG_STATE_HOME:-$HOME/.local/state}/autoupgrade

    if [[ -f $1/src/autoupgrade.sh && -d $1/hosts && ! -f $conf/hosts.conf ]]; then
        printf '%s\n' "$1/hosts"
    elif [[ $2 == conf ]]; then
        printf '%s\n' "$conf"
    else
        printf '%s\n' "$state"
    fi
}

# Host names: the hosts file first, then the hosts of the deployment log
_deploy_hosts() {
    local file

    file=${DEPLOY_HOSTS:-$(_deploy_dir "$1" conf)/hosts.conf}

    if [[ -f $file ]]; then
        sed 's/#.*//' "$file" | awk 'NF { print $1 }'
    fi

    file=${DEPLOY_LOG:-$(_deploy_dir "$1" state)/deployments.log}

    if [[ -f $file ]]; then
        cut -f 2 "$file"
    fi
}

# _deploy_list CUR WORD... - a comma separated list: the last item is
# completed, the ones before it are kept
_deploy_list() {
    local cur=$1 pre=""
    shift

    if [[ $cur == *,* ]]; then
        pre=${cur%,*},
        cur=${cur##*,}
    fi

    compopt -o nospace 2>/dev/null
    mapfile -t COMPREPLY < <(compgen -P "$pre" -W "$*" -- "$cur")
}

# _deploy_keys FILE - the setting names of a configuration example
_deploy_keys() {
    if [[ -f $1 ]]; then
        sed -n 's/^#\{0,1\}\([A-Z][A-Z0-9_]*\)=.*/\1/p' "$1" | sort -u
    fi
}

_deploy() {
    local cur prev prev2 top opts
    cur=${COMP_WORDS[COMP_CWORD]}
    prev=${COMP_WORDS[COMP_CWORD - 1]}
    prev2=""

    if ((COMP_CWORD > 1)); then
        prev2=${COMP_WORDS[COMP_CWORD - 2]}
    fi

    top=$(_deploy_top)

    # "--run=": bash splits the word at "=", so "--run" "=" "dry-r"
    if [[ ($prev == --run || $prev == --log) && $cur == = ]]; then
        prev2=$prev
        prev="="
        cur=""
    fi

    if [[ $prev == = && $prev2 == --run ]]; then
        _deploy_list "$cur" dry-run no-reboot reboot-if-needed no-notify verbose wait
        return 0
    fi

    # "--log=": the list, the newest few, or a file on the host
    if [[ $prev == = && $prev2 == --log ]]; then
        mapfile -t COMPREPLY < <(compgen -W "list 1 2 3 4 5" -- "$cur")
        return 0
    fi

    case "$prev" in
    --config | --secrets)
        compopt -o filenames 2>/dev/null
        mapfile -t COMPREPLY < <(compgen -f -- "$cur")
        return 0
        ;;
    --route)
        mapfile -t COMPREPLY < <(compgen -W "auto primary alt" -- "$cur")
        return 0
        ;;
    --exclude)
        # Host names are single words
        # shellcheck disable=SC2046
        _deploy_list "$cur" $(_deploy_hosts "$top" | sort -u)
        return 0
        ;;
    --set)
        compopt -o nospace 2>/dev/null
        mapfile -t COMPREPLY < <(compgen -S = -W "$(_deploy_keys "$top/etc/autoupgrade.conf.example")" -- "$cur")
        return 0
        ;;
    --secret)
        compopt -o nospace 2>/dev/null
        mapfile -t COMPREPLY < <(compgen -S = -W "$(_deploy_keys "$top/etc/secrets.example")" -- "$cur")
        return 0
        ;;
    --ask-secret)
        mapfile -t COMPREPLY < <(compgen -W "$(_deploy_keys "$top/etc/secrets.example")" -- "$cur")
        return 0
        ;;
    -p | --port | -j | --jobs | --timeout | --reboot-wait | --schedule-time | --via)
        return 0
        ;;
    esac

    if [[ $cur == -* ]]; then
        # The options as the usage lists them: "--run[=OPTION,...]" gives
        # "--run" and "--run="
        opts=$("$top/tools/deploy.sh" --help 2>/dev/null |
            awk '/^  -/ {
                for (i = 1; i <= NF && $i ~ /^-/; i++) {
                    o = $i
                    sub(/,$/, "", o)
                    if (sub(/\[=.*/, "", o))
                        print o "="
                    print o
                }
            }')
        mapfile -t COMPREPLY < <(compgen -W "$opts --help" -- "$cur")

        # "--run=" takes its options right after the "="
        if [[ ${#COMPREPLY[@]} == 1 && ${COMPREPLY[0]} == *= ]]; then
            compopt -o nospace 2>/dev/null
        fi

        return 0
    fi

    mapfile -t COMPREPLY < <(compgen -W "$(_deploy_hosts "$top" | sort -u)" -- "$cur")
}

complete -F _deploy deploy.sh autoupgrade-deploy
