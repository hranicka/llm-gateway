# AGENTS

## Project overview

LLM Gateway — a Go single-port proxy that manages model-serving backends on demand. It starts, monitors, and kills backend processes, and proxies requests.

## File structure

`scripts/server/` holds installers for the gateway host (backends, apps, updates, cleanup); `scripts/client/` holds installers for developer-machine clients (Pi, dsh).

```
cmd/gateway/main.go    — entry point, HTTP server setup, signal/shutdown handling
tools.go               — external tool dependencies (golangci-lint)
internal/config/config.go — YAML loading, validation, model config (kind: api|web)
internal/manager/manager.go — process lifecycle: start, monitor (Wait goroutine), shutdown
internal/manager/install.go — install/uninstall commands
internal/api/api.go   — RootHandler dispatcher: gateway API routes, index page, web-app cookie proxy; /app/<name> launcher
internal/api/security.go — Host allowlist, bearer/cookie auth middleware
config/example.yaml   — example configuration file
config/systemd.service — systemd service unit file
compose.yml           — local development with Docker
Makefile              — build, test, lint targets
scripts/server/install-basalt.sh — Basalt v0.8.0 + Qwen4-35B-A3B-NVFP4 (512K ctx, DFlash 2, GPU dynamic vision) installer & gateway config exporter
scripts/server/install-qwen-image-sdcpp.sh — sd-server + Qwen-Image-2.1 models installer
scripts/server/install-open-webui.sh — Open WebUI front-end (own systemd service, gateway API client)
scripts/server/install-comfyui.sh — ComfyUI graph-workflow app (gateway-managed kind: web, symlinked models)
config/comfyui-workflows/ — gateway-owned ComfyUI edit workflows (masked edit, keep subject, multi-reference), installed by install-comfyui.sh
scripts/client/install-pi.sh — Pi agent install + sync of config/pi/agent (models, settings, extensions, agents, prompts) into ~/.pi/agent
scripts/client/install-dsh.sh, scripts/client/dsh — dsh launcher (symlinked into ~/.local/bin; `dsh update` mirrors the profile patch into config/dsh)
scripts/client/install-omp.sh, scripts/client/install-opencode.sh — sync config/omp (models.yml copied, profile config.yml merged) and config/opencode into ~/.omp and ~/.config/opencode
scripts/client/install-claude.sh — syncs config/claude (CLAUDE.md, agents, model settings) into ~/.claude; never touches credentials
scripts/client/install-antigravity.sh — installs config/antigravity/plugins/opencode-delegation into ~/.gemini/config/plugins/opencode-delegation/ and migrates any older loose global install
config/antigravity/   — Antigravity opencode-delegation plugin (stdio MCP server with healthcheck & usage log, skill, and always-on rule)
config/pi/agent/      — Pi config: models.json, settings.json, subagent-roles.json, extensions/ (subagent, memory, restore, vision), agents/, prompts/ (incl. glimmer-orchestrate.md)
scripts/server/update.sh     — re-runs installed backends' installers in "latest" mode (llama, basalt, sdcpp, comfyui, openwebui)
scripts/server/cleanup.sh    — dry-run/--apply removal of model downloads the config and ComfyUI workflows no longer reference
.github/workflows/ci.yml — CI: lint, vet, test, build
.github/workflows/release.yml — release: lint, test, build, create GitHub release
```

## How to build & run

```bash
make build
./llm-gateway
```

### Testing & Linting

```bash
make test     # Run vet, lint, and tests
make all      # Run vet, lint, tests, and build
make tools    # Install dev tools (golangci-lint)
```

### Docker development

```bash
make docker   # Run in docker-compose
make docker-down   # Stop container
```

## Rules

- Check `README.md` before making changes — it tracks the public contract.
- Update `README.md` after any change to the config format, endpoints, or behavior.
- Keep all fields required in config — no defaults.
- All logging uses `slog` with `AddSource: true`.
- Shared mutable state (`currentModel`, `activeCmd`, `currentBackend`) is protected by `mu` (`sync.RWMutex`). Never access these without holding the lock.
- The app is configurable via `config.yaml` (copy from `config.example.yaml`).
- Map iteration is non-deterministic: always sort keys before iterating (`buildCommand`, `modelsHandler`).
- Prefer simplicity over complexity. Remove validation that doesn't add value.
