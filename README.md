# runpod-session.sh

Manages RunPod Ollama pods for use with opencode. Handles the full session
lifecycle: finding or creating a pod, waiting for Ollama to be ready,
repointing a local nginx proxy at it, and warming up models into VRAM.

Your clients never see the pod URL. They all point at a fixed
`http://127.0.0.1:11434`, and each run repoints the proxy at the current pod,
so a new pod means zero config edits anywhere.

**Requires:** `curl`, `jq`, `nginx`, plus the one-time setup below.

---

## Why a proxy and not a tunnel

RunPod's CDN routes traffic by the **`Host` header**. A raw L4 tunnel
(socat/ncat) forwards whatever `Host:` the client sends (`127.0.0.1`), which
the CDN answers with `403 Forbidden`. The proxy therefore has to be
HTTP-aware and rewrite `Host` to the pod's hostname, which nginx does
naturally. (Measured against a live pod: wrong `Host` gives 403, rewritten
`Host` gives 404 for a stopped pod and 200 for a running one.)

Two upstream TLS details are equally load-bearing, both in the template:

- `proxy_ssl_server_name on;` plus `proxy_ssl_name <pod-host>;`. nginx sends
  **no SNI** on `proxy_ssl` connections by default, and the CDN refuses any
  handshake without it. Symptom is a 502 on every path, with
  `SSL alert number 40` (handshake_failure) in `/var/log/nginx/error.log`.
  Note that `curl` cannot reproduce this, it always sends SNI; use
  `openssl s_client -connect <ip>:443` with no `-servername` to see it.
- The pod host also publishes AAAA records. On a network without an IPv6
  route nginx logs `Network is unreachable` for the v6 address. That alone
  is survivable as long as a v4 address succeeds, which is why
  `runpod-session` passes `--ipv4` to every `curl`.

---

## Why the GPU list is shorter than the dashboard

A pod that mounts a network volume can only run in that volume's data center,
so the only GPUs worth offering are the ones with **secure-cloud capacity in
that one region**. `runpod-session` reads the volume's `dataCenterId` and asks
for prices scoped to it, which is why it may list five GPUs where the web
dashboard lists thirty.

The dashboard is not filtered by network volume unless you set its "Network
volume" selector. Set it and the two lists agree.

The scoping has to go **inside** the `lowestPrice(input:)` argument:

```graphql
lowestPrice(input: { gpuCount: 1, secureCloud: true, dataCenterId: "EUR-IS-1" })
```

Filtering on the `gpuTypes.secureCloud` field instead is a trap. That field
only means the type exists on secure cloud *somewhere*, so the price you get
back is the cheapest **community-cloud** offer in **any** region: wrong number,
and unbuyable here. An earlier version did exactly that and offered 24 GPUs at
community prices, most of which could only ever fail with `SUPPLY_CONSTRAINT`
after you had already answered a prompt for them.

GPUs with no secure capacity in the volume's data center price as `null` and
drop out of the list, which is the intended behaviour. The same query returns
`stockStatus`, shown next to each candidate.

---

## Prerequisites (one time)

1. Install nginx (on Slackware, the SlackBuild from slackbuilds.org). Confirm
   `/etc/nginx/nginx.conf` contains `include /etc/nginx/conf.d/*.conf;` inside
   its `http {}` block, and that nginx was built `--with-http_ssl_module`.

2. Deploy the proxy files from this repo:

   ```sh
   sudo install -m 644 etc/runpod.conf           /etc/runpod.conf
   sudo install -m 644 etc/runpod-proxy.template /etc/runpod-proxy.template
   sudo install -m 755 -o root -g root etc/runpod-proxy-set /usr/local/sbin/runpod-proxy-set
   sudo chmod +x /etc/rc.d/rc.nginx    # so nginx starts at boot
   ```

3. Rendering the nginx config and reloading needs root, so add **one** narrow
   sudoers rule with `visudo`:

   ```
   danix ALL=(root) NOPASSWD: /usr/local/sbin/runpod-proxy-set
   ```

   `NOPASSWD` is required, not a convenience: without it every pod spin-up
   stops to prompt for a password and the script can't run unattended.

   Do **not** instead make `/etc/nginx/conf.d/` group-writable. The nginx
   master parses that config as root, so write access there is equivalent to
   root (`user root;`, arbitrary `proxy_pass`), and reloading still requires
   signalling a root-owned process. The helper takes only a `host:port` and
   validates it strictly, which is what makes the NOPASSWD rule safe.

4. Point your clients at the proxy, once:

   - `~/.config/opencode/opencode.jsonc` → `http://127.0.0.1:11434/v1`
   - `transart.py` → `OLLAMA_HOST = "http://127.0.0.1:11434"`
   - publisher `config.toml` → `ollama_host = "http://127.0.0.1:11434"`

   Port 11434 is Ollama's default, so anything that already defaults to
   `localhost:11434` needs no change at all.

---

## First Run

```bash
chmod +x runpod-session.sh
mv runpod-session.sh ~/bin/runpod-session

runpod-session   # creates ~/.config/runpod-session/config and exits
```

Edit the config file and fill in at minimum `RUNPOD_API_KEY`, then re-run.

### Bash completion (optional)

```sh
sudo cp runpod-session-completion.bash /etc/bash_completion.d/
```

This is a **copy**, not a symlink, so re-run that command after every edit to
the file in this repo or your shell keeps completing against the old version.

---

## Config File

Location: `~/.config/runpod-session/config`

```bash
RUNPOD_API_KEY=""                          # RunPod API key (Restricted, GraphQL Read/Write)

NETWORK_VOLUME_NAME="danixland-storage"    # Network volume name as shown in RunPod dashboard
OLLAMA_MODELS_PATH="/workspace/models"     # Path to models on the network volume

DEFAULT_MODEL="qwen3-coder:latest"         # Model warmed up when --model is not passed
WARMUP_MODELS="qwen3-coder:latest translategemma:27b"  # All models on this pod (space-separated)
WARMUP_NUM_CTX=32768                       # num_ctx sent with the warmup request

DEFAULT_GPU_TYPE=""                        # Preferred GPU display name, empty = cheapest available
MAX_PRICE_PER_HR=2.50                      # Hard $/hr ceiling — will not exceed this

CONTAINER_DISK_GB=15                       # Ephemeral container disk (not the network volume)
GPU_COUNT=1
STARTUP_TIMEOUT=240                        # Seconds to wait for Ollama before giving up

PROXY_PORT=11434                           # Local proxy port; must match PORT in /etc/runpod.conf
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
4. If **not found** (or `--new`) — queries the secure-cloud GPUs available **in
   the network volume's data center** within your price ceiling, sorted by
   price with preferred GPU first; prompts confirmation per GPU (showing its
   stock level) and tries the next on supply constraints; creates a new pod
   with the correct env vars (`OLLAMA_HOST`, `OLLAMA_MODELS`,
   `OLLAMA_LOAD_TIMEOUT`, `OLLAMA_KEEP_ALIVE=1h`)
5. Waits for Ollama's `/api/tags` to respond (polls every 5s)
6. Repoints the local proxy at the new pod via
   `sudo -n /usr/local/sbin/runpod-proxy-set <pod-host>:443`, then verifies
   `http://127.0.0.1:11434/v1/models` returns 200 (retried, since `nginx -s
   reload` returns before the old workers have finished draining)
7. Sends a `POST /api/generate` with `"hi"` to load the model into VRAM
8. Saves session state to `~/.config/runpod-session/state.json`

It does **not** touch any client config. Because every client points at the
fixed proxy address, there is nothing per-session to rewrite: you configure
opencode (and anything else) once, by hand, and the script only moves the
proxy underneath them.

Readiness polling and warmup talk to the pod **directly**, not through the
proxy, because the proxy is only repointed once the pod answers.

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

Partial match, case-insensitive. Falls back to the cheapest available GPU if
the preferred type is unavailable. Only GPUs with secure-cloud capacity in the
network volume's data center are offered at all, see the section below.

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
- Ollama reachability (probed directly, so it is independent of the proxy)
- Which models are on the volume (`/api/tags`) and, separately, which are
  actually resident in VRAM (`/api/ps`) — they are not the same thing
- Proxy reachability, and what upstream it currently points at. If that
  upstream isn't the pod above, it says `stale` and tells you to re-run.
- Last session record (start time, model, URL)

### Delete a pod, keeping your models

```bash
runpod-session --terminate <pod-id>
```

Permanently deletes one pod. The **network volume is not touched**: it is a
separate RunPod resource, and `podTerminate` takes only a pod id, so your
models stay put and the next pod mounts them again.

Requires typing the pod id back to confirm, or `--yes` to skip that. Use
`--status` to see the ids. Tab completion fills them in.

Use this to clean up stopped pods you no longer want. A stopped pod costs
nothing per hour for the GPU, but the volume keeps accruing storage
(~$0.002/hr) whether or not any pod exists.

### Stop the running pod

```bash
runpod-session --stop
```

Asks for confirmation, then stops the pod. The network volume continues to
accrue storage costs (~$0.002/hr) while stopped. Models and data are preserved.

### Stop without confirmation (for scripts)

```bash
runpod-session --stop --yes
```

Skips the confirmation prompt. Use `-y` as shorthand. Designed for system
scripts (e.g. a shutdown hook) where interactive input isn't available.

---

## Combining Flags

```bash
# Force new pod, prefer specific GPU, warm up both models
runpod-session --new --gpu-type "RTX PRO 6000" --all-models

# New pod with higher price ceiling for a session needing a bigger GPU
runpod-session --new --max-price 3.00 --model qwen3-coder:latest

# Stop pod non-interactively from a shutdown script
runpod-session --stop --yes
```

---

## Files

| Path | Purpose |
|---|---|
| `~/.config/runpod-session/config` | Configuration (API key, defaults) |
| `~/.config/runpod-session/state.json` | Last session state (pod ID, URL, model, timestamp) |
| `/etc/runpod.conf` | Proxy state: which pod nginx currently points at |
| `/etc/runpod-proxy.template` | nginx server block, rendered on each repoint |
| `/etc/nginx/conf.d/runpod-proxy.conf` | The rendered config (never edit by hand) |
| `/usr/local/sbin/runpod-proxy-set` | Root helper that renders and reloads nginx |
| `/etc/bash_completion.d/runpod-session-completion.bash` | Bash completion (a copy, redeploy after edits) |
| `etc/` in this repo | Reference copies of the three deployed files above |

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
- If a repoint fails, the helper rolls back both the rendered nginx config and
  `UPSTREAM` in `/etc/runpod.conf`, so the two never disagree
- `--stop` preserves the pod and volume (resumable later); `--terminate`, or
  `D` in the restart prompt, permanently deletes the pod but leaves the volume
  intact
- If several pods match "ollama", `--status` lists them all and a session start
  says which one it picked (running pods are preferred). Delete the extras with
  `--terminate`

---

## License

Copyright (C) 2026 Danilo M. <danix@danix.xyz>

This program is free software; you can redistribute it and/or modify it under
the terms of the GNU General Public License **version 2** as published by the
Free Software Foundation. See [LICENSE](LICENSE) for the full text.

This program is distributed in the hope that it will be useful, but WITHOUT
ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
FOR A PARTICULAR PURPOSE.

## Development Approach

This project is developed using AI-assisted tools. Code is generated with the help of AI based on human-provided specifications, design decisions, and iterative feedback.

All contributions are reviewed, tested, and curated by the maintainer before being included in the codebase. AI is used as a productivity and exploration tool, while human oversight remains central to all decisions.

The goal is to combine the flexibility of AI-assisted development with standard open-source practices such as transparency, review, and accountability.
