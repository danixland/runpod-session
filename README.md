# runpod-session.sh

Manages RunPod Ollama pods for use with opencode. Handles the full session
lifecycle: finding or creating a pod, waiting for Ollama to be ready,
patching `opencode.jsonc` with the correct proxy URL, and warming up models
into VRAM.

**Requires:** `curl`, `jq`

---

## First Run

```bash
chmod +x runpod-session.sh
mv runpod-session.sh ~/bin/runpod-session

runpod-session   # creates ~/.config/runpod-session/config and exits
```

Edit the config file and fill in at minimum `RUNPOD_API_KEY`, then re-run.

---

## Config File

Location: `~/.config/runpod-session/config`

```bash
RUNPOD_API_KEY=""                          # RunPod API key (Restricted, GraphQL Read/Write)

NETWORK_VOLUME_NAME="danixland-storage"    # Network volume name as shown in RunPod dashboard
OPENCODE_PROVIDER="runpod"                 # Must match the key in opencode.jsonc "provider" block
OLLAMA_MODELS_PATH="/workspace/models"     # Path to models on the network volume

DEFAULT_MODEL="qwen3-coder:latest"         # Model warmed up when --model is not passed
WARMUP_MODELS="qwen3-coder:latest translategemma:27b"  # All models on this pod (space-separated)

DEFAULT_GPU_TYPE=""                        # Preferred GPU display name, empty = cheapest available
MAX_PRICE_PER_HR=2.50                      # Hard $/hr ceiling — will not exceed this

CONTAINER_DISK_GB=15                       # Ephemeral container disk (not the network volume)
GPU_COUNT=1
STARTUP_TIMEOUT=240                        # Seconds to wait for Ollama before giving up
```

### API Key

Create a **Restricted** key in RunPod Settings → API Keys with:
- `api.runpod.io/graphql` → **Read / Write**
- `api.runpod.ai` → **None**

---

## What the Script Does on Each Run

1. Queries RunPod for any pod with "ollama" in its name
2. If found **running** — checks if Ollama is actually reachable; waits if not
3. If found **stopped** — asks: Restart / Delete and create new / Abort
4. If **not found** (or `--new`) — queries available secure-cloud GPUs within
   your price ceiling, shows the selection, asks for confirmation, then creates
   a new pod with the correct env vars (`OLLAMA_HOST`, `OLLAMA_MODELS`,
   `OLLAMA_KEEP_ALIVE=1h`)
5. Waits for Ollama's `/api/tags` to respond (polls every 5s)
6. Patches `~/.config/opencode/opencode.jsonc`:
   - `provider.runpod.options.baseURL` → new proxy URL
   - `model` → `runpod/<DEFAULT_MODEL>`
   - `provider.runpod.models` → merges all `WARMUP_MODELS` in (preserves existing per-model config)
   - A `.bak` backup is written before any changes
7. Sends a `POST /api/generate` with `"hi"` to load the model into VRAM
8. Saves session state to `~/.config/runpod-session/state.json`

---

## Usage

### Start a typical session

```bash
runpod-session
```

Uses `DEFAULT_MODEL` from config for warmup. Restarts an existing stopped pod
if one is found, or creates a new one.

### Start with a specific model warmed up

```bash
runpod-session --model qwen3-coder:latest
runpod-session --model translategemma:27b
```

### Warm up all models at once

```bash
runpod-session --all-models
```

Warms up every model listed in `WARMUP_MODELS`. Takes longer but both models
will be in VRAM immediately.

### Force a new pod (skip restart logic)

```bash
runpod-session --new
```

Ignores any existing pod and creates a fresh one. Useful if the existing pod
is on a bad host or you want a different GPU.

### Specify GPU preference

```bash
runpod-session --gpu-type "RTX PRO 6000"
runpod-session --gpu-type "A100"
```

Partial match, case-insensitive. Falls back to cheapest available secure-cloud
GPU if the preferred type is unavailable.

### Set a different price ceiling for this session

```bash
runpod-session --max-price 1.00
runpod-session --max-price 3.00
```

Overrides `MAX_PRICE_PER_HR` from config for this run only.

### Check pod status and cost

```bash
runpod-session --status
```

Queries RunPod live and shows:
- Pod ID, GPU, status
- Current rate and cost for this session (calculated from uptime)
- Ollama reachability
- Which models are currently loaded in VRAM
- Last session record (start time, model, URL)

### Stop the running pod

```bash
runpod-session --stop
```

Asks for confirmation, then stops the pod. The network volume continues to
accrue storage costs (~$0.002/hr) while stopped. Models and data are preserved.

---

## Combining Flags

```bash
# Force new pod, prefer specific GPU, warm up both models
runpod-session --new --gpu-type "RTX PRO 6000" --all-models

# New pod with higher price ceiling for a session needing a bigger GPU
runpod-session --new --max-price 3.00 --model qwen3-coder:latest
```

---

## Files

| Path | Purpose |
|---|---|
| `~/.config/runpod-session/config` | Configuration (API key, defaults) |
| `~/.config/runpod-session/state.json` | Last session state (pod ID, URL, model, timestamp) |
| `~/.config/opencode/opencode.jsonc` | Patched on every session start |
| `~/.config/opencode/opencode.jsonc.bak` | Backup written before each patch |

---

## Notes

- The script uses `--ipv4` on all curl calls to avoid IPv6 connection failures
  on this network
- Models are stored on the network volume at `/workspace/models` — no re-download
  on pod restart
- `OLLAMA_KEEP_ALIVE=1h` means an idle model unloads after 1 hour; the pod keeps
  running but VRAM is freed
- Warmup (`/api/generate`) can take up to ~80 seconds for large models while
  they load from the volume into VRAM — the script waits up to 300s
- The pod is matched by name containing "ollama" — don't rename it in the
  RunPod dashboard or the script won't find it
- `--stop` preserves the pod and volume (resumable later); terminating a pod
  via `D` in the restart prompt permanently deletes it but leaves the volume intact
