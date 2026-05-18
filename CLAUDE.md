# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What This Is

Single-file Bash script (`runpod-session.sh`) that manages RunPod Ollama pod lifecycle for use with opencode. Handles pod create/restart/stop, waits for Ollama readiness, patches `opencode.jsonc` with the new proxy URL, and warms up models into VRAM.

Runtime deps: `curl`, `jq`

## Running / Testing

No build step. Test manually:

```bash
bash -n runpod-session.sh          # syntax check
shellcheck runpod-session.sh       # lint (install shellcheck if missing)
./runpod-session.sh --help
./runpod-session.sh --status       # read-only; safe to run anytime
```

`--status` and `--stop` are the only subcommands that won't touch `opencode.jsonc` or create pods. `--yes` / `-y` skips confirmation prompts (used with `--stop` in non-interactive scripts).

## Architecture

All logic lives in `runpod-session.sh`. Execution flow in `main()`:

1. **Pod discovery** — `get_pods()` → `find_ollama_pod()`: finds any pod whose name contains "ollama" (case-insensitive). Pod identity is name-based, not ID-based.
2. **Pod lifecycle** — `restart_pod` / `terminate_pod` / `create_pod`: all go through `gql()` which wraps every GraphQL call with auth and error handling.
3. **GPU selection** — `get_gpu_candidates()`: queries all GPU types, filters to secure cloud + price ceiling, sorts by price, bubbles preferred GPU to front. Caller iterates and calls `create_pod` until one succeeds (SUPPLY_CONSTRAINT → try next).
4. **Readiness poll** — `wait_for_pod()`: polls `/api/tags` every `POLL_INTERVAL` seconds up to `STARTUP_TIMEOUT`.
5. **Config patching** — `patch_opencode_config()`: uses `jq *` (recursive merge) to update `baseURL` and `model` without clobbering existing per-model overrides. Writes `.bak` first. `patch_external_configs()` handles optional `TRANSART_SCRIPT` and `PUBLISHER_CONFIG` via `sed`.
6. **Warmup** — `warmup_model()`: POST to `/api/generate` with `"hi"` to preload into VRAM.
7. **State** — `save_state()` writes `~/.config/runpod-session/state.json`.

## Config

`~/.config/runpod-session/config` (sourced as shell). Auto-created on first run with instructions. The `config` file in this repo is a template/example.

Key variables: `RUNPOD_API_KEY`, `NETWORK_VOLUME_NAME`, `DEFAULT_MODEL`, `WARMUP_MODELS` (space-separated), `DEFAULT_GPU_TYPE`, `MAX_PRICE_PER_HR`, `OLLAMA_MODELS_PATH`, `TRANSART_SCRIPT`, `PUBLISHER_CONFIG`.

## Files in This Repo

- `runpod-session.sh` — main script
- `config` — template config (copy to `~/.config/runpod-session/config`)
- `runpod-session-completion.bash` — bash completion; source or install to `~/.local/share/bash-completion/completions/runpod-session`

## Conventions

- All RunPod GraphQL calls go through `gql()` — never call `curl` directly against the API.
- `log`/`ok`/`warn`/`die` for all user-facing output (colored, to stderr except die which exits).
- `--ipv4` on every `curl` call — required to avoid IPv6 failures on this network.
- Pod URL pattern: `https://<pod-id>-11434.proxy.runpod.net`
- opencode needs `/v1` suffix; transart/publisher need bare URL (no `/v1`).
