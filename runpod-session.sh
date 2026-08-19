#!/usr/bin/env bash
# runpod-session.sh — Manage RunPod Ollama sessions for opencode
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
#
# Usage:
#   runpod-session.sh [OPTIONS]
#
# Options:
#   --model MODEL        Ollama model tag to warm up (e.g. qwen3-coder:latest)
#                        Defaults to DEFAULT_MODEL in config
#   --all-models         Warm up ALL models listed in WARMUP_MODELS config
#   --gpu-type 'NAME'    Preferred GPU display name (partial match, case-insensitive)
#   --max-price PRICE    Max $/hr ceiling (default: MAX_PRICE_PER_HR in config)
#   --new                Force creation of a new pod (skip restart logic)
#   --stop               Stop the current running pod (resumable, keeps volume)
#   --terminate POD_ID   Permanently delete one pod; network volume is untouched
#   --yes                Skip confirmation prompts (for use in scripts)
#   --status             Show current session state and reachability
#   --help               Show this help
#
# Requires: curl, jq
# Config:   ~/.config/runpod-session/config  (auto-created on first run)

set -euo pipefail

# ─── Paths ────────────────────────────────────────────────────────────────────
SESSION_CONFIG_DIR="$HOME/.config/runpod-session"
SESSION_CONFIG="$SESSION_CONFIG_DIR/config"
SESSION_STATE="$SESSION_CONFIG_DIR/state.json"
RUNPOD_API="https://api.runpod.io/graphql"

# ─── Defaults (overridden by config file) ─────────────────────────────────────
OLLAMA_IMAGE="ollama/ollama:latest"
NETWORK_VOLUME_NAME="danixland-storage"
DEFAULT_MODEL="qwen3-coder:latest"
WARMUP_MODELS="qwen3-coder:latest translategemma:27b"
MAX_PRICE_PER_HR=2.50
CONTAINER_DISK_GB=15
DEFAULT_GPU_TYPE=""
GPU_COUNT=1
POLL_INTERVAL=5
STARTUP_TIMEOUT=240
WARMUP_NUM_CTX=32768

# Local nginx proxy (see etc/ in this repo). All clients point at this fixed
# address; runpod-session repoints the proxy at the new pod on every run.
# Must match PORT in /etc/runpod.conf.
PROXY_PORT=11434

# ─── Colors ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

log()  { echo -e "${CYAN}[runpod]${RESET} $*" >&2; }
ok()   { echo -e "${GREEN}[ok]${RESET} $*" >&2; }
warn() { echo -e "${YELLOW}[warn]${RESET} $*" >&2; }
die()  { echo -e "${RED}[error]${RESET} $*" >&2; exit 1; }

# ─── Dependency check ─────────────────────────────────────────────────────────
for cmd in curl jq; do
    command -v "$cmd" &>/dev/null || die "Required command not found: $cmd"
done

# ─── Config bootstrap ─────────────────────────────────────────────────────────
mkdir -p "$SESSION_CONFIG_DIR"

if [[ ! -f "$SESSION_CONFIG" ]]; then
    warn "No config found — creating $SESSION_CONFIG"
    cat > "$SESSION_CONFIG" <<'CONF'
# runpod-session configuration — edit then re-run.

RUNPOD_API_KEY=""

# Network volume name as shown in RunPod dashboard
NETWORK_VOLUME_NAME="danixland-storage"

# Model to activate by default (used when --model is not passed)
DEFAULT_MODEL="qwen3-coder:latest"

# All models that live on this pod — space-separated Ollama tags.
# These get registered in opencode.json and are warmed up with --all-models.
WARMUP_MODELS="qwen3-coder:latest translategemma:27b"

# GPU selection
DEFAULT_GPU_TYPE=""        # e.g. "RTX PRO 6000" — empty = cheapest available
MAX_PRICE_PER_HR=2.50      # hard $/hr ceiling

# Pod configuration
CONTAINER_DISK_GB=15
GPU_COUNT=1
STARTUP_TIMEOUT=240        # seconds before giving up waiting for Ollama
WARMUP_NUM_CTX=32768       # num_ctx used when warming up models into VRAM

# Local nginx proxy — must match PORT in /etc/runpod.conf
PROXY_PORT=11434
CONF
    echo ""
    echo -e "${YELLOW}Edit ${BOLD}$SESSION_CONFIG${RESET}${YELLOW}, set RUNPOD_API_KEY, then re-run.${RESET}"
    exit 0
fi

# shellcheck source=/dev/null
source "$SESSION_CONFIG"

# Derived, not configured: depends on PROXY_PORT from the config above.
PROXY_URL="http://127.0.0.1:${PROXY_PORT}"
PROXY_HELPER="/usr/local/sbin/runpod-proxy-set"
PROXY_CONF="/etc/runpod.conf"
[[ -z "${RUNPOD_API_KEY:-}" ]] && die "RUNPOD_API_KEY not set in $SESSION_CONFIG"

# ─── Argument parsing ─────────────────────────────────────────────────────────
OPT_MODEL="${DEFAULT_MODEL}"
OPT_ALL_MODELS=0
OPT_GPU_TYPE="${DEFAULT_GPU_TYPE:-}"
OPT_MAX_PRICE="${MAX_PRICE_PER_HR}"
OPT_FORCE_NEW=0
OPT_STOP=0
OPT_STATUS=0
OPT_TERMINATE=""
OPT_YES=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --model)       OPT_MODEL="$2";      shift 2 ;;
        --all-models)  OPT_ALL_MODELS=1;    shift   ;;
        --gpu-type)    OPT_GPU_TYPE="$2";   shift 2 ;;
        --max-price)   OPT_MAX_PRICE="$2";  shift 2 ;;
        --new)         OPT_FORCE_NEW=1;     shift   ;;
        --stop)        OPT_STOP=1;          shift   ;;
        --yes|-y)      OPT_YES=1;           shift   ;;
        --status)      OPT_STATUS=1;        shift   ;;
        --terminate)   [[ -n "${2:-}" ]] || die "--terminate needs a pod id (see --status)"
                       OPT_TERMINATE="$2"; shift 2 ;;
        --help|-h)     sed -n '2,18p' "$0"; exit 0  ;;
        *) die "Unknown option: $1  (use --help)" ;;
    esac
done

# ─── RunPod GraphQL helper ────────────────────────────────────────────────────
gql() {
    local err
    local response
    response=$(curl --ipv4 -s \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $RUNPOD_API_KEY" \
        -d "$1" \
        "$RUNPOD_API")
    if [[ $? -ne 0 || -z "$response" ]]; then
        die "RunPod API request failed — check API key and connectivity"
    fi
    err=$(echo "$response" | jq -r '.errors[0].message // empty' 2>/dev/null || true)
    [[ -n "$err" ]] && die "RunPod API error: $err"
    echo "$response"
}

# ─── Pod queries ──────────────────────────────────────────────────────────────
get_pods() {
    gql '{"query":"{ myself { pods { id name desiredStatus costPerHr runtime { uptimeInSeconds } machine { gpuDisplayName } } } }"}'
}

find_ollama_pods() {
    # Returns a JSON array of every pod matching "ollama" in its name, running
    # ones first so [0] is the sensible default when several exist.
    echo "$1" | jq -c '
        [ .data.myself.pods[]? | select(.name | test("ollama"; "i")) ]
        | sort_by(if .desiredStatus == "RUNNING" then 0 else 1 end)
    ' 2>/dev/null || echo '[]'
}

find_ollama_pod() {
    # Single best pod (running preferred), or empty string. Kept for callers
    # that only ever act on one pod.
    local pods
    pods=$(find_ollama_pods "$1")
    echo "$pods" | jq -c '.[0] // empty' 2>/dev/null
}

# ─── --status subcommand ──────────────────────────────────────────────────────
# ─── Proxy status ─────────────────────────────────────────────────────────────
#
# Reports what the local nginx proxy currently points at, and whether that is
# still the pod we just found. Read-only: never calls sudo.
#
show_proxy_status() {
    local pod_id="$1"

    if [[ ! -r "$PROXY_CONF" ]]; then
        echo -e "  Proxy:    ${YELLOW}not installed${RESET} (no $PROXY_CONF)"
        return 0
    fi

    # Parse rather than source: this is a root-owned file, and sourcing it
    # would dump arbitrary assignments into this shell.
    local upstream
    upstream=$(grep '^UPSTREAM=' "$PROXY_CONF" | tail -n1 | cut -d'"' -f2)

    local code
    code=$(curl -s --ipv4 -o /dev/null -w '%{http_code}' --max-time 5 \
        "${PROXY_URL}/v1/models" 2>/dev/null || echo 000)

    if [[ "$code" == "200" ]]; then
        echo -e "  Proxy:    ${GREEN}reachable${RESET}  ${PROXY_URL}"
    else
        echo -e "  Proxy:    ${YELLOW}not reachable${RESET}  ${PROXY_URL} (HTTP $code)"
    fi

    if [[ -n "$pod_id" && "$upstream" != "${pod_id}-11434."* ]]; then
        echo -e "  Upstream: ${YELLOW}${upstream}${RESET}"
        echo -e "            ${YELLOW}stale — run runpod-session to repoint at ${pod_id}${RESET}"
    else
        echo -e "  Upstream: ${upstream}"
    fi
}

cmd_status() {
    echo ""
    echo -e "${BOLD}runpod-session status${RESET}"
    echo ""

    # ── Live pod data from API ────────────────────────────────────────────────
    local pods_json all_pods pod_json pod_count
    pods_json=$(get_pods)
    all_pods=$(find_ollama_pods "$pods_json")
    pod_count=$(echo "$all_pods" | jq 'length')
    pod_json=$(echo "$all_pods" | jq -c '.[0] // empty')

    if [[ -n "$pod_json" ]]; then
        local pod_id status gpu cost_hr uptime_sec cost_so_far
        pod_id=$(echo "$pod_json"     | jq -r '.id')
        status=$(echo "$pod_json"     | jq -r '.desiredStatus')
        gpu=$(echo "$pod_json"        | jq -r '.machine.gpuDisplayName // "?"')
        cost_hr=$(echo "$pod_json"    | jq -r '.costPerHr // 0')
        uptime_sec=$(echo "$pod_json" | jq -r '.runtime.uptimeInSeconds // 0')

        # Calculate cost: (uptime_seconds / 3600) * cost_per_hr
        cost_so_far=$(echo "$uptime_sec $cost_hr" | awk '{printf "%.4f", ($1/3600)*$2}')
        uptime_human=$(echo "$uptime_sec" | awk '{
            h=int($1/3600); m=int(($1%3600)/60); s=$1%60
            if (h>0) printf "%dh %dm %ds", h, m, s
            else if (m>0) printf "%dm %ds", m, s
            else printf "%ds", s
        }')

        echo -e "  Pod:      ${BOLD}${pod_id}${RESET}"
        echo -e "  GPU:      ${gpu}"
        echo -e "  Status:   ${status}"
        echo -e "  Rate:     \$${cost_hr}/hr"
        if [[ "$status" == "RUNNING" ]]; then
            echo -e "  Uptime:   ${uptime_human}"
            echo -e "  Cost:     \$${cost_so_far} this session"
        else
            echo -e "  Uptime:   —"
            echo -e "  Cost:     —"
        fi
        echo ""

        # ── Ollama reachability ───────────────────────────────────────────────
        local base="https://${pod_id}-11434.proxy.runpod.net"
        local tags_response
        tags_response=$(curl -s --ipv4 --max-time 5 "${base}/api/tags" 2>/dev/null || true)
        if echo "$tags_response" | jq -e '.models' > /dev/null 2>&1; then
            echo -e "  Ollama:   ${GREEN}reachable${RESET}"

            # /api/tags lists what is on the volume; /api/ps lists what is
            # actually resident in VRAM. They are not the same thing.
            local on_disk ps_response loaded
            on_disk=$(echo "$tags_response" | jq -r '.models[].name' 2>/dev/null || true)
            [[ -n "$on_disk" ]] && echo -e "  On disk:  $(echo "$on_disk" | tr '\n' ' ')"

            ps_response=$(curl -s --ipv4 --max-time 5 "${base}/api/ps" 2>/dev/null || true)
            loaded=$(echo "$ps_response" | jq -r '.models[]?.name' 2>/dev/null || true)
            if [[ -n "$loaded" ]]; then
                echo -e "  In VRAM:  ${GREEN}$(echo "$loaded" | tr '\n' ' ')${RESET}"
            else
                echo -e "  In VRAM:  none (model will load on first request)"
            fi
        else
            echo -e "  Ollama:   ${YELLOW}not reachable${RESET}"
        fi

        show_proxy_status "$pod_id"

        if [[ "$pod_count" -gt 1 ]]; then
            echo ""
            echo -e "  ${BOLD}Other pods:${RESET}"
            echo "$all_pods" | jq -r '.[1:][] |
                "  \(.id)  \(.desiredStatus)  $\(.costPerHr // 0)/hr  \(.machine.gpuDisplayName // "?")  \(.name)"'
            echo -e "  ${CYAN}Stopped pods keep the network volume and cost ~\$0.002/hr storage.${RESET}"
            echo -e "  ${CYAN}Delete one with: runpod-session --terminate <pod-id>${RESET}"
        fi
    else
        echo -e "  ${YELLOW}No Ollama pod found in your account.${RESET}"
        echo ""
        show_proxy_status ""
    fi

    # ── Saved session state ───────────────────────────────────────────────────
    if [[ -f "$SESSION_STATE" ]]; then
        echo ""
        echo -e "  ${BOLD}Last session record:${RESET}"
        jq -r '"  Started:  \(.started_at)\n  Model:    \(.model)\n  URL:      \(.ollama_url)"' \
            "$SESSION_STATE"
    fi

    echo ""
}

# ─── Pod lifecycle ────────────────────────────────────────────────────────────
restart_pod() {
    log "Restarting pod $1 ..."
    gql "{\"query\":\"mutation { podResume(input: { podId: \\\"$1\\\", gpuCount: $GPU_COUNT }) { id desiredStatus } }\"}" > /dev/null
}

stop_pod() {
    log "Stopping pod $1 ..."
    gql "{\"query\":\"mutation { podStop(input: { podId: \\\"$1\\\" }) { id desiredStatus } }\"}" > /dev/null
    ok "Pod stopped. Storage costs continue while stopped (~\$0.002/hr)."
}

terminate_pod() {
    log "Terminating pod $1 ..."
    gql "{\"query\":\"mutation { podTerminate(input: { podId: \\\"$1\\\" }) }\"}" > /dev/null
    ok "Pod terminated."
}

# ─── --stop subcommand ────────────────────────────────────────────────────────
cmd_stop() {
    local pod_id=""
    if [[ -f "$SESSION_STATE" ]]; then
        pod_id=$(jq -r '.pod_id' "$SESSION_STATE")
    else
        local pods_json pod_json
        pods_json=$(get_pods)
        pod_json=$(find_ollama_pod "$pods_json")
        [[ -z "$pod_json" ]] && die "No Ollama pod found in your account."
        pod_id=$(echo "$pod_json" | jq -r '.id')
    fi
    if [[ $OPT_YES -eq 0 ]]; then
        echo -n "  Stop pod $pod_id? [y/N] "
        read -r confirm
        [[ "${confirm,,}" != "y" ]] && { log "Aborted."; exit 0; }
    fi
    stop_pod "$pod_id"
    rm -f "$SESSION_STATE"
}

# ─── GPU selection ────────────────────────────────────────────────────────────
# Returns a JSON array of candidates sorted by price (preferred first if set).
# Caller iterates and tries each until one succeeds.
get_gpu_candidates() {
    local preferred="$1" max_price="$2" dc="$3"
    log "Querying available GPUs (secure cloud, ${dc}, max \$$max_price/hr) ..." >&2

    # secureCloud + dataCenterId must both go inside lowestPrice(input:), not just
    # the gpuTypes filter: without them the price is the cheapest community-cloud
    # offer in any region, which is both wrong and unbuyable here. A GPU with no
    # secure capacity in $dc prices as null and drops out — that is the whole
    # point, it would only fail later with SUPPLY_CONSTRAINT.
    local query result candidates
    query=$(jq -n --arg dc "$dc" \
        '{query: "{ gpuTypes { id displayName memoryInGb lowestPrice(input: { gpuCount: 1, secureCloud: true, dataCenterId: \"" + $dc + "\" }) { uninterruptablePrice stockStatus } } }"}')
    result=$(curl -s --ipv4 \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $RUNPOD_API_KEY" \
        -d "$query" \
        "$RUNPOD_API")

    candidates=$(echo "$result" | jq -c \
        --arg max "$max_price" \
        '[.data.gpuTypes[]
          | select((.lowestPrice.uninterruptablePrice // 0) > 0)
          | select(.lowestPrice.uninterruptablePrice <= ($max | tonumber))
          | { id: .id, name: .displayName, vram: .memoryInGb,
              price: .lowestPrice.uninterruptablePrice,
              stock: (.lowestPrice.stockStatus // "?") }
         ] | sort_by(.price)')

    [[ -z "$candidates" || "$candidates" == "[]" ]] && \
        die "No GPUs on secure cloud in $dc within \$$max_price/hr. Try --max-price."

    # Bubble preferred GPU to front so it's tried first
    if [[ -n "$preferred" ]]; then
        local reordered
        reordered=$(echo "$candidates" | jq -c \
            --arg p "$preferred" \
            '( [.[] | select(.name | test($p; "i"))] ) +
             ( [.[] | select(.name | test($p; "i") | not)] )')
        local pcount
        pcount=$(echo "$reordered" | jq 'map(select(.name | test($p; "i"))) | length' --arg p "$preferred" 2>/dev/null || echo 0)
        if [[ "$pcount" -eq 0 ]]; then
            warn "Preferred GPU '$preferred' not in catalog within price limit. Will try all." >&2
        fi
        candidates="$reordered"
    fi

    echo "$candidates"
}

# ─── Network volume ───────────────────────────────────────────────────────────
# Echoes "<id> <dataCenterId>" — the DC matters because a pod that mounts the
# volume can only run in that DC, so GPU candidates must be filtered to it.
get_network_volume_id() {
    local result vol_line
    result=$(curl -s --ipv4 \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $RUNPOD_API_KEY" \
        -d '{"query":"{ myself { networkVolumes { id name dataCenterId } } }"}' \
        "$RUNPOD_API")
    vol_line=$(echo "$result" | jq -r \
        --arg n "$NETWORK_VOLUME_NAME" \
        '.data.myself.networkVolumes[] | select(.name == $n) | "\(.id) \(.dataCenterId)"')
    [[ -z "$vol_line" ]] && die "Network volume '$NETWORK_VOLUME_NAME' not found."
    echo "$vol_line"
}

# ─── Create pod ───────────────────────────────────────────────────────────────
create_pod() {
    local gpu_id="$1" vol_id="$2"
    log "Creating pod ..."

    # Build env array — omit OLLAMA_MODELS entry if path is unset
    local env_json
    env_json='[{"key":"OLLAMA_HOST","value":"0.0.0.0"},{"key":"OLLAMA_LOAD_TIMEOUT","value":"10m"},{"key":"OLLAMA_KEEP_ALIVE","value":"1h"}]'
    if [[ -n "${OLLAMA_MODELS_PATH:-}" ]]; then
        env_json=$(echo "$env_json" | jq \
            --arg v "$OLLAMA_MODELS_PATH" \
            '. + [{"key":"OLLAMA_MODELS","value":$v}]')
    fi

    local payload
    payload=$(jq -n \
        --arg gpu_id    "$gpu_id" \
        --arg vol_id    "$vol_id" \
        --arg image     "$OLLAMA_IMAGE" \
        --argjson gpu_count   "$GPU_COUNT" \
        --argjson disk        "$CONTAINER_DISK_GB" \
        --argjson env         "$env_json" \
        --arg     pod_name    "ollama-$(date +%d%m%Y_%H%M)" \
        '{query: "mutation($input: PodFindAndDeployOnDemandInput!) { podFindAndDeployOnDemand(input: $input) { id } }",
          variables: { input: {
            cloudType: "SECURE",
            gpuCount: $gpu_count,
            volumeInGb: 0,
            containerDiskInGb: $disk,
            minVcpuCount: 4,
            minMemoryInGb: 15,
            gpuTypeId: $gpu_id,
            name: $pod_name,
            imageName: $image,
            ports: "11434/http",
            volumeMountPath: "/workspace",
            networkVolumeId: $vol_id,
            env: $env
          }}}')

    local result pod_id err_code
    result=$(curl -s --ipv4 \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $RUNPOD_API_KEY" \
        -d "$payload" \
        "$RUNPOD_API")

    pod_id=$(echo "$result" | jq -r '.data.podFindAndDeployOnDemand.id // empty')
    if [[ -n "$pod_id" ]]; then
        echo "$pod_id"
        return 0
    fi

    err_code=$(echo "$result" | jq -r '.errors[0].extensions.code // empty')
    if [[ "$err_code" == "SUPPLY_CONSTRAINT" ]]; then
        warn "No supply for GPU $gpu_id — trying next candidate ..." >&2
        return 1
    fi
    die "Pod creation failed. Response: $result"
}

# ─── Wait for Ollama ──────────────────────────────────────────────────────────
wait_for_pod() {
    local pod_id="$1"
    local url="https://${pod_id}-11434.proxy.runpod.net"
    local elapsed=0
    log "Polling $url/api/tags (timeout: ${STARTUP_TIMEOUT}s) ..."
    while (( elapsed < STARTUP_TIMEOUT )); do
        local response
        response=$(curl -s --ipv4 --max-time 5 "${url}/api/tags" 2>/dev/null || true)
        if echo "$response" | jq -e '.models' > /dev/null 2>&1; then
            echo ""; ok "Ollama is up."; return 0
        fi
        printf "  [%3ds] waiting...\r" "$elapsed"
        sleep "$POLL_INTERVAL"
        (( elapsed += POLL_INTERVAL ))
    done
    echo ""
    die "Timed out after ${STARTUP_TIMEOUT}s. Check the RunPod dashboard."
}

# ─── Point the local proxy at the new pod ────────────────────────────────────
#
# Clients never see the pod URL: they all talk to $PROXY_URL, a local nginx
# that rewrites the Host header and forwards to the pod. RunPod's CDN routes
# by Host, so a raw L4 tunnel gets a 403 and the proxy has to be HTTP-aware.
#
# Rendering the nginx config and reloading needs root, so that part lives in
# $PROXY_HELPER, called through a single NOPASSWD sudoers rule. We pass it
# host:port only; it validates strictly before touching anything.
#
point_proxy_at_pod() {
    local pod_id="$1"
    local upstream="${pod_id}-11434.proxy.runpod.net:443"

    log "Pointing local proxy at $upstream ..."

    # -n: fail loudly on a missing sudoers rule rather than hanging on a
    # password prompt (this box has Defaults targetpw, so it would ask for
    # root's password and block an otherwise unattended run).
    sudo -n "$PROXY_HELPER" "$upstream" \
        || die "proxy update failed — is $PROXY_HELPER installed and the NOPASSWD sudoers rule in place?"

    # Verify end to end through the proxy. Unprivileged, so it stays here
    # rather than in the root helper.
    #
    # Retried, because `nginx -s reload` returns as soon as the master accepts
    # the signal: old workers keep serving until they drain, so a verify fired
    # immediately can still reach the *previous* upstream and get its 404.
    local code attempt
    for attempt in 1 2 3 4 5; do
        code=$(curl -s --ipv4 -o /dev/null -w '%{http_code}' --max-time 20 \
            "${PROXY_URL}/v1/models" 2>/dev/null || echo 000)
        [[ "$code" == "200" ]] && break
        sleep 2
    done
    [[ "$code" == "200" ]] \
        || die "proxy reloaded but ${PROXY_URL}/v1/models returned HTTP $code — check /var/log/nginx/error.log"

    ok "Proxy live: ${PROXY_URL} -> ${upstream}"
}

# ─── Warm up one model ────────────────────────────────────────────────────────
warmup_model() {
    local pod_id="$1" model="$2"
    local base="https://${pod_id}-11434.proxy.runpod.net"

    log "Warming up '$model' into VRAM ..."

    if curl -s --ipv4 --max-time 300 -X POST "${base}/api/generate" \
        -H "Content-Type: application/json" \
        -d "{\"model\": \"$model\", \"prompt\": \"hi\", \"stream\": false, \"options\": {\"num_ctx\": ${WARMUP_NUM_CTX:-32768}}}" \
        > /dev/null 2>&1; then
        ok "  '$model' is loaded."
    else
        warn "  Warmup for '$model' failed — model will load on first use."
    fi
}

# ─── State persistence ────────────────────────────────────────────────────────
save_state() {
    jq -n \
        --arg pod_id "$1" \
        --arg url    "$2" \
        --arg model  "$3" \
        --arg ts     "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{ pod_id: $pod_id, ollama_url: $url, model: $model, started_at: $ts }' \
        > "$SESSION_STATE"
}

# ─── --terminate subcommand ───────────────────────────────────────────────────
#
# Permanently deletes ONE pod by id. The network volume is a separate resource
# and is never touched: podTerminate takes only a podId, so models on the
# volume survive and a future pod can mount it again.
#
cmd_terminate() {
    local target="$1"

    local pods_json all_pods pod_json
    pods_json=$(get_pods)
    all_pods=$(find_ollama_pods "$pods_json")
    pod_json=$(echo "$all_pods" | jq -c --arg id "$target" '.[] | select(.id == $id)')

    [[ -z "$pod_json" ]] && die "No Ollama pod with id '$target' in your account. Run --status to list them."

    local name status gpu
    name=$(echo   "$pod_json" | jq -r '.name')
    status=$(echo "$pod_json" | jq -r '.desiredStatus')
    gpu=$(echo    "$pod_json" | jq -r '.machine.gpuDisplayName // "?"')

    echo ""
    echo -e "  Pod:    ${BOLD}${target}${RESET}  ${name}"
    echo -e "  Status: ${status}   GPU: ${gpu}"
    echo ""
    if [[ "$status" == "RUNNING" ]]; then
        warn "This pod is RUNNING. Terminating destroys it immediately."
    fi
    echo -e "  ${BOLD}This permanently deletes the pod.${RESET}"
    echo -e "  The network volume '${NETWORK_VOLUME_NAME}' and your models are NOT affected."
    echo ""

    if [[ $OPT_YES -eq 0 ]]; then
        echo -n "  Type the pod id to confirm: "
        read -r confirm
        [[ "$confirm" != "$target" ]] && { log "Aborted."; exit 0; }
    fi

    terminate_pod "$target"

    # If the proxy still points at the pod we just deleted, say so: nothing
    # else will notice until the next session start.
    if [[ -r "$PROXY_CONF" ]]; then
        local upstream
        upstream=$(grep '^UPSTREAM=' "$PROXY_CONF" | tail -n1 | cut -d'"' -f2)
        [[ "$upstream" == "${target}-11434."* ]] && \
            warn "The local proxy still points at this pod. Start a session to repoint it."
    fi

    # Drop stale session state for this pod.
    if [[ -f "$SESSION_STATE" ]] && [[ "$(jq -r '.pod_id' "$SESSION_STATE" 2>/dev/null)" == "$target" ]]; then
        rm -f "$SESSION_STATE"
    fi
}

# ─── Main ─────────────────────────────────────────────────────────────────────
main() {
    [[ $OPT_STATUS -eq 1 ]] && { cmd_status; exit 0; }
    [[ $OPT_STOP   -eq 1 ]] && { cmd_stop;   exit 0; }
    [[ -n "$OPT_TERMINATE" ]] && { cmd_terminate "$OPT_TERMINATE"; exit 0; }

    echo -e "${BOLD}runpod-session${RESET} — Ollama on RunPod → opencode"
    echo ""

    local pod_id=""
    local _skip_wait=0

    # ── 1. Existing pod check ─────────────────────────────────────────────────
    if [[ $OPT_FORCE_NEW -eq 0 ]]; then
        log "Checking for existing Ollama pods ..."
        local pods_json pod_json
        pods_json=$(get_pods)
        local _all_pods _n
        _all_pods=$(find_ollama_pods "$pods_json")
        _n=$(echo "$_all_pods" | jq 'length')
        pod_json=$(echo "$_all_pods" | jq -c '.[0] // empty')

        # Several matching pods: say so rather than silently taking one. The
        # list is sorted running-first, so [0] is the sane default.
        if [[ "$_n" -gt 1 ]]; then
            warn "${_n} pods match \"ollama\":"
            echo "$_all_pods" | jq -r '.[] |
                "    \(.id)  \(.desiredStatus)  $\(.costPerHr // 0)/hr  \(.name)"' >&2
            log "Using $(echo "$pod_json" | jq -r '.id') (running pods first)."
            log "Delete an unwanted one with: runpod-session --terminate <pod-id>"
        fi

        if [[ -n "$pod_json" ]]; then
            pod_id=$(echo "$pod_json" | jq -r '.id')
            local status gpu cost
            status=$(echo "$pod_json" | jq -r '.desiredStatus')
            gpu=$(echo "$pod_json"    | jq -r '.machine.gpuDisplayName // "?"')
            cost=$(echo "$pod_json"   | jq -r '.costPerHr // "?"')

            echo -e "  Found: ${BOLD}${pod_id}${RESET}  GPU: ${gpu}  \$${cost}/hr  Status: ${status}"
            echo ""

            case "$status" in
                RUNNING)
                    local _check
                    _check=$(curl -s --ipv4 --max-time 5                         "https://${pod_id}-11434.proxy.runpod.net/api/tags" 2>/dev/null || true)
                    if echo "$_check" | jq -e '.models' > /dev/null 2>&1; then
                        ok "Already running and reachable — skipping startup sequence."
                        _skip_wait=1
                    else
                        log "Pod is running but Ollama not yet reachable — waiting ..."
                    fi
                    ;;
                EXITED|STOPPED)
                    echo -n "  [R]estart  [D]elete and create new  [A]bort  [R/d/a]: "
                    read -r choice
                    case "${choice,,}" in
                        d) terminate_pod "$pod_id"; pod_id="" ;;
                        a) log "Aborted."; exit 0 ;;
                        *) restart_pod "$pod_id" ;;
                    esac
                    ;;
                *)
                    warn "Unexpected pod state '$status' — ignoring this pod."
                    pod_id=""
                    ;;
            esac
        else
            log "No existing Ollama pod found."
        fi
    fi

    # ── 2. Create new pod if needed ───────────────────────────────────────────
    if [[ -z "$pod_id" ]]; then
        local vol_id vol_dc candidates gpu_json gpu_id gpu_name gpu_vram gpu_price gpu_stock
        read -r vol_id vol_dc <<< "$(get_network_volume_id)"
        ok "Volume: ${NETWORK_VOLUME_NAME} ($vol_id) in ${vol_dc}"

        candidates=$(get_gpu_candidates "$OPT_GPU_TYPE" "$OPT_MAX_PRICE" "$vol_dc")
        local count
        count=$(echo "$candidates" | jq 'length')
        [[ "$count" -eq 0 ]] && die "No GPU candidates found."

        log "${count} GPU options within budget. Will prompt for each."

        local i=0
        while [[ $i -lt $count ]]; do
            gpu_json=$(echo "$candidates" | jq -c --argjson i "$i" '.[$i]')
            gpu_id=$(echo "$gpu_json"    | jq -r '.id')
            gpu_name=$(echo "$gpu_json"  | jq -r '.name')
            gpu_vram=$(echo "$gpu_json"  | jq -r '.vram')
            gpu_price=$(echo "$gpu_json" | jq -r '.price')
            gpu_stock=$(echo "$gpu_json" | jq -r '.stock')

            echo ""
            echo -e "  ${BOLD}${gpu_name}${RESET}  ${gpu_vram}GB VRAM  \$${gpu_price}/hr  stock: ${gpu_stock}"
            echo -n "  Create pod with this GPU? [Y/n/a(bort)] "
            read -r choice
            case "${choice,,}" in
                a) log "Aborted."; exit 0 ;;
                n) (( i++ )) || true; continue ;;
            esac

            if pod_id=$(create_pod "$gpu_id" "$vol_id"); then
                ok "Pod created: $pod_id  GPU: ${gpu_name}"
                break
            fi
            (( i++ )) || true
        done

        [[ -z "$pod_id" ]] && die "All ${count} GPU candidates exhausted. Try --max-price or later."
    fi

    # ── 3. Wait for Ollama if needed ─────────────────────────────────────────
    if [[ "${_skip_wait:-0}" != "1" ]]; then
        wait_for_pod "$pod_id"
    fi

    # ── 4. Point the local proxy at this pod ──────────────────────────────────
    # After wait_for_pod on purpose: never repoint at a pod that isn't answering.
    point_proxy_at_pod "$pod_id"

    # Clients use the fixed proxy address, so this is the URL that matters now.
    local ollama_url="${PROXY_URL}/v1"

    # ── 6. Warmup ─────────────────────────────────────────────────────────────
    if [[ $OPT_ALL_MODELS -eq 1 ]]; then
        for m in $WARMUP_MODELS; do
            warmup_model "$pod_id" "$m"
        done
    elif [[ -n "$OPT_MODEL" ]]; then
        warmup_model "$pod_id" "$OPT_MODEL"
    else
        warn "No warmup requested. Use --model MODEL or --all-models."
    fi

    # ── 7. Save state ─────────────────────────────────────────────────────────
    save_state "$pod_id" "$ollama_url" "$OPT_MODEL"

    # ── 8. Done ───────────────────────────────────────────────────────────────
    echo ""
    echo -e "${BOLD}${GREEN}Ready.${RESET}"
    printf "  Pod:   %s\n" "$pod_id"
    printf "  URL:   %s\n" "$ollama_url"
    printf "  Proxy: %s -> %s\n" "$PROXY_URL" "${pod_id}-11434.proxy.runpod.net:443"
    printf "  Run:   opencode\n"
    echo ""
}

main "$@"
