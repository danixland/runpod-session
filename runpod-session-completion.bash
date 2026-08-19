#
# Copyright (C) 2026 Danilo M. <danix@danix.xyz>
#
# This program is free software; you can redistribute it and/or modify
# it under the terms of the GNU General Public License version 2 as
# published by the Free Software Foundation.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program; if not, write to the Free Software
# Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.
#
# bash completion for runpod-session
# Source this file or drop it in /etc/bash_completion.d/ or
# ~/.local/share/bash-completion/completions/runpod-session

_runpod_session_models() {
    local cfg="$HOME/.config/runpod-session/config"
    [[ -f "$cfg" ]] || return
    local warmup
    warmup=$(bash -c "source '$cfg' 2>/dev/null; echo \${WARMUP_MODELS:-}")
    echo "$warmup"
}

_runpod_session_pods() {
    # Pod ids straight from the API; needs jq and a configured key. Silent on
    # any failure so completion never blocks the prompt.
    local cfg="$HOME/.config/runpod-session/config"
    [[ -f "$cfg" ]] || return
    command -v jq >/dev/null 2>&1 || return
    local key
    key=$(bash -c "source '$cfg' 2>/dev/null; echo \${RUNPOD_API_KEY:-}")
    [[ -n "$key" ]] || return
    curl -s --ipv4 --max-time 4 -X POST "https://api.runpod.io/graphql" \
        -H "Content-Type: application/json" -H "Authorization: Bearer $key" \
        -d '{"query":"{ myself { pods { id name } } }"}' 2>/dev/null \
        | jq -r '.data.myself.pods[]? | select(.name | test("ollama";"i")) | .id' 2>/dev/null
}

_runpod_session() {
    local cur prev words cword
    _init_completion || return

    local all_opts="--model --all-models --gpu-type --max-price --new --stop --terminate --yes --status --help"

    case "$prev" in
        --terminate)
            local pods
            pods=$(_runpod_session_pods)
            COMPREPLY=( $(compgen -W "$pods" -- "$cur") )
            return
            ;;
        --model)
            local models
            models=$(_runpod_session_models)
            COMPREPLY=( $(compgen -W "$models" -- "$cur") )
            return
            ;;
        --gpu-type)
            # Common RunPod GPU display names — static list, no API call
            local gpus="RTX\ 4090 RTX\ 4080 RTX\ 3090 A100\ SXM A100\ PCIe A40 RTX\ A6000 RTX\ PRO\ 6000 H100\ SXM H100\ PCIe L40S"
            COMPREPLY=( $(compgen -W "$gpus" -- "$cur") )
            return
            ;;
        --max-price)
            COMPREPLY=( $(compgen -W "0.50 1.00 1.50 2.00 2.50 3.00 4.00 5.00" -- "$cur") )
            return
            ;;
    esac

    # Filter out already-used flags (except repeatable ones — none here)
    local used_opts=()
    local w
    for w in "${words[@]}"; do
        [[ "$w" == --* ]] && used_opts+=("$w")
    done

    local remaining_opts=""
    local opt
    for opt in $all_opts; do
        local already=0
        for w in "${used_opts[@]}"; do
            [[ "$w" == "$opt" ]] && already=1 && break
        done
        [[ $already -eq 0 ]] && remaining_opts+=" $opt"
    done

    COMPREPLY=( $(compgen -W "$remaining_opts" -- "$cur") )
}

complete -F _runpod_session runpod-session
complete -F _runpod_session runpod-session.sh
