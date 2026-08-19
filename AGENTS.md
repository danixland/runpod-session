# AGENTS.md

Guidance for coding agents working in this repository, shared across every
agent tool (Claude Code, opencode, etc). This is the single source of truth;
`CLAUDE.md` only points here.

## What This Is

Bash script (`runpod-session.sh`) that manages RunPod Ollama pod lifecycle for use with opencode. Handles pod create/restart/stop, waits for Ollama readiness, repoints a local nginx proxy at the new pod, and warms up models into VRAM.

Clients do not see the pod URL. They all point at `http://127.0.0.1:11434`, a local nginx reverse proxy; each run repoints that proxy at the current pod. RunPod's CDN routes by the `Host` header, so a raw L4 tunnel gets a 403 and the proxy must be HTTP-aware (it rewrites `Host` to the pod hostname).

Runtime deps: `curl`, `jq`, `nginx`, and a one-time root setup (see README "Prerequisites").

## Running / Testing

No build step. Test manually:

```bash
bash -n runpod-session.sh          # syntax check
shellcheck runpod-session.sh       # lint (install shellcheck if missing)
./runpod-session.sh --help
./runpod-session.sh --status       # read-only; safe to run anytime
```

`--status`, `--stop` and `--terminate` are the only subcommands that won't create pods, and the only ones that never invoke `sudo`. `--terminate <pod-id>` deletes one pod and requires typing the id back (or `--yes`); it never touches the network volume, since `podTerminate` takes only a pod id. `--yes` / `-y` skips confirmation prompts (used with `--stop` in non-interactive scripts).

## Architecture

All logic lives in `runpod-session.sh`. Execution flow in `main()`:

1. **Pod discovery** — `get_pods()` → `find_ollama_pods()` returns every matching pod as a JSON array, sorted running-first; `find_ollama_pod()` wraps it for callers that want just the best one. Matching is on the name containing "ollama" (case-insensitive), so identity is name-based, not ID-based. When more than one matches, `--status` lists them and `main()` says which it chose rather than silently taking `[0]`.
2. **Pod lifecycle** — `restart_pod` / `terminate_pod` / `create_pod`: all go through `gql()` which wraps every GraphQL call with auth and error handling.
3. **GPU selection** — `get_gpu_candidates()`: queries all GPU types, filters to price ceiling, sorts by price, bubbles preferred GPU to front. Caller iterates and calls `create_pod` until one succeeds (SUPPLY_CONSTRAINT → try next). Scoping happens **inside** `lowestPrice(input:)` via `secureCloud: true` and `dataCenterId: <volume's DC>`, not by filtering `gpuTypes.secureCloud` — that field only means the type exists on secure cloud *somewhere*, so filtering on it returns community-cloud prices for GPUs with no secure capacity in the volume's region. A GPU with no secure capacity in that DC prices as `null` and drops out, which is the point: it could only fail later with SUPPLY_CONSTRAINT. `get_network_volume_id()` therefore echoes `"<id> <dataCenterId>"`, since a pod mounting the volume is pinned to its DC.
4. **Readiness poll** — `wait_for_pod()`: polls `/api/tags` every `POLL_INTERVAL` seconds up to `STARTUP_TIMEOUT`.
5. **Proxy repoint** — `point_proxy_at_pod()`: calls `sudo -n /usr/local/sbin/runpod-proxy-set <host:port>`, then verifies `GET $PROXY_URL/v1/models` returns 200. Called *after* `wait_for_pod`, never before. The verify retries 5x/2s because `nginx -s reload` returns once the master accepts the signal, while old workers keep serving the previous upstream until they drain — a single-shot verify can get that dead pod's 404.
5b. **(no client patching)** — the script never edits `opencode.jsonc` or any other client config. All clients point at the fixed proxy address and are configured once by hand. An earlier version patched them per session; that is gone, along with a latent bug (`jq` cannot parse the `//` comments in a real `.jsonc`, so the merge silently no-opped).
6. **Warmup** — `warmup_model()`: POST to `/api/generate` with `"hi"` to preload into VRAM.
7. **State** — `save_state()` writes `~/.config/runpod-session/state.json`.

## Config

`~/.config/runpod-session/config` (sourced as shell). Auto-created on first run with instructions. The `config` file in this repo is a template/example.

Key variables: `RUNPOD_API_KEY`, `NETWORK_VOLUME_NAME`, `DEFAULT_MODEL`, `WARMUP_MODELS` (space-separated), `DEFAULT_GPU_TYPE`, `MAX_PRICE_PER_HR`, `OLLAMA_MODELS_PATH`, `PROXY_PORT` (must match `PORT` in `/etc/runpod.conf`).

Pods are created as `ollama-DDMMYYYY_HHMM`. Discovery matches any pod whose name contains "ollama" (case-insensitive), so keep that prefix on manually-created pods too.

## Files in This Repo

- `runpod-session.sh` — main script
- `config` — template config (copy to `~/.config/runpod-session/config`)
- `runpod-session-completion.bash` — bash completion. Deployed as a **copy** at `/etc/bash_completion.d/runpod-session-completion.bash`, deliberately not a symlink. So after every edit to the file in this repo, copy it over again or the shell keeps completing against the old version:

  ```bash
  sudo cp runpod-session-completion.bash /etc/bash_completion.d/
  ```
- `etc/` — reference copies of the deployed system files: `runpod-proxy-set` (root helper), `runpod-proxy.template` (nginx server block), `runpod.conf` (proxy state). Edit here, then redeploy with the commands in the README.
- `LICENSE` — GPLv2, version 2 only. Every shell source file carries a matching header notice; add one to any new source file.
- `README.md` — user-facing docs. `AGENTS.md` is the agent-facing counterpart, `CLAUDE.md` only points at it.

## Verified vs Untested

Verified live: the proxy path end to end (200, incremental streaming, model
resident in VRAM); a pod swap with **zero client edits**, which is the whole
point of the nginx design; `--terminate`'s success path; the root helper's
validation and rollback; the GPU query returning exactly the set the dashboard
shows when filtered to the volume's data center.

Not yet exercised: a full `--new` run through the data-center-scoped candidate
list (the query was tested in isolation, not inside `main()`), and the retry
in the proxy verify, which only fires when the reload actually races. Also
unconfirmed whether opencode's `reasoning_effort` reaches Ollama's `think`
through `/v1`; `/api/chat` responds to the levels but `/v1` accepted the field
with no measurable change. Ollama's `think` takes only `true`, `false`, `low`,
`medium`, `high`, `max` — a numeric budget is rejected outright.

## Conventions

- All RunPod GraphQL calls go through `gql()` — never call `curl` directly against the API.
- `log`/`ok`/`warn`/`die` for all user-facing output (colored, to stderr except die which exits).
- `--ipv4` on every `curl` call — required to avoid IPv6 failures on this network.
- Pod URL pattern: `https://<pod-id>-11434.proxy.runpod.net`
- The nginx template needs **both** `proxy_set_header Host` (CDN routes by it, else 403) and `proxy_ssl_server_name on` + `proxy_ssl_name` (CDN refuses a handshake with no SNI, else 502 with `SSL alert number 40`). Removing either breaks the proxy in a way that looks like a dead pod. `curl` always sends SNI so it cannot reproduce the second one.
- `wait_for_pod()` and `warmup_model()` hit the **pod URL directly**, never the proxy. The proxy is only repointed after readiness, so polling through it would poll the previous, possibly dead, upstream. Do not "simplify" these onto `$PROXY_URL`.
- The **only** privileged operation is `sudo -n /usr/local/sbin/runpod-proxy-set <host:port>`. Never add another `sudo` call. The helper takes `host:port` rather than a URL so that URL parsing stays unprivileged; it validates strictly because a NOPASSWD rule without validation is a NOPASSWD rule for arbitrary nginx config (the root nginx master parses what it renders).
- opencode needs the `/v1` suffix; transart/publisher use the bare proxy URL. Both are fixed constants, set once by hand, never touched by the script.
- `--status` reports on-disk models from `/api/tags` and VRAM-resident ones from `/api/ps`. Do not conflate them: `/api/tags` lists everything on the network volume whether loaded or not.
