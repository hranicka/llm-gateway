# LLM Gateway

An OpenAI-compatible proxy that manages model-serving backends on demand. It loads models based on the `model` field in requests, ensuring efficient VRAM usage by switching models sequentially.

## Why this gateway?

We created this lean proxy to seamlessly switch between multiple specialized models (e.g., Plan and Build models) within OpenCode. While tools like Ollama support model switching, they often abstract away the underlying engine and do not provide the granular fine-tuning and optimization capabilities of native model servers.

Running on consumer hardware typically means only one single quantized model can fit in VRAM at a time, yet modern development workflows require different models for different purposes. This gateway automatically switches them on demand while allowing you to leverage the maximum native configuration. This includes taking advantage of specific compilation targets (like ROCm, CUDA, or Metal) and low-level runtime flags (such as flash attention, precise layer offloading, and context tuning) that higher-level wrappers tend to hide.

## Features

- **On-demand loading**: Automatically starts the configured backend for requested models.
- **Predictable VRAM**: Kills the previous model before starting a new one.
- **Fast switching**: Requests for an already-loaded model are proxied immediately.
- **Sequential execution**: Proxied requests are processed strictly one at a time. Concurrent client sessions (e.g. coding agents spawning parallel subagents) queue at the gateway instead of interleaving on the single loaded backend or triggering model switches that would kill an in-flight stream.
- **OpenAI- and Anthropic-compatible**: Supports `/v1/chat/completions`, `/v1/completions`, the OpenAI Responses API (`/v1/responses`) and the Anthropic Messages API (`/v1/messages`, so Claude Code and similar clients can use local models).
- **Image models as chat models**: a web model flagged `image_chat: true` shows up in `/v1/models` and answers `/v1/chat/completions` by rendering the last user message (or editing the images attached to it) and replying with the image — so any chat UI, Open WebUI's model picker included, can "chat" with Qwen-Image.
- **Image generation and editing**: Supports OpenAI-style `/v1/images/generations` and `/v1/images/edits` (multipart uploads) for image backends (e.g. `sd-server` from stable-diffusion.cpp).
- **Decision models**: Supports `kind: decision` backends (e.g. Cloudflare clef on llama-server) via `POST /v1/systemone` — a state plus a question schema in, per-option probabilities out in a single forward pass.
- **Web apps in the browser**: Backends with `kind: web` (sd-server, ComfyUI, …) get their full web UI proxied through the gateway — open `http://<gateway>/`, click the app, and it loads like llama-server loads for a chat request, including websockets.

## How it Works

1. **Request**: A client sends a request to `/v1/chat/completions` (or `/v1/completions`) specifying a `model`.
2. **Model Switch**:
    - If the model is already running, the request is proxied immediately.
    - If not, the gateway shuts down the current backend process (using `SIGTERM`, falling back to `SIGKILL`), waits for it to exit, and then starts the new one.
3. **Readiness**: The gateway polls the model's health endpoint (default `/health`) before proxying the request. If the endpoint returns 404, it automatically falls back to `/v1/models` (for backends like vLLM that lack a `/health` route). A backend that exits before becoming ready is started once more after the usual GPU cooldown — an occasional startup crash right after another model freed the GPU then never reaches the client.
4. **Monitoring**: If a model process exits unexpectedly, the gateway resets its state and will reload it on the next request.

**Web apps** (`kind: web`) work the same way, but the trigger is a browser: opening `/app/<name>` pins the app via cookie and redirects to `/`, from where every request — page, assets, API calls, websocket — is reverse-proxied to the app backend. Loading it kills whatever chat model currently holds the VRAM, exactly like a chat request would.

**Decision models** (`kind: decision`, e.g. Cloudflare clef) never generate text: `POST /v1/systemone` with a `state` string and a `questions` schema, and the backend returns a probability for every allowed option of every question in a single forward pass (llama-server ≥ b11430). The gateway requires the usual `"model"` field in the body for routing — an extra field upstream tolerates and echoes. Chat requests to a decision model are rejected with a pointer to `/v1/systemone`:

```bash
curl http://<gateway>/v1/systemone -H "Content-Type: application/json" -d '{
  "model": "clef-flash",
  "state": "Customer message: I was charged twice for my order last week and nobody has replied.",
  "questions": {
    "route":   {"type": "choice", "instructions": "Which team should handle this?",
                "criteria": {"billing": null, "shipping": null, "technical": null}},
    "angry":   {"type": "noul",   "instructions": "Is the customer angry?"},
    "urgency": {"type": "score",  "instructions": "How urgent is this?",
                "criteria": ["can wait", "this week", "today", "right now"]}
  }
}'
```

```json
{"model":"clef-flash","answers":{"route":{"type":"choice","choice":"billing","probabilities":{"billing":0.975,"shipping":0.015,"technical":0.009},"confidence":0.963},"angry":{"type":"noul","noul":0.53},"urgency":{"type":"score","score":2.32,"legend":{"0":"can wait","1":"this week","2":"today","3":"right now"},"probabilities":{"0":0.03,"1":0.13,"2":0.33,"3":0.51},"confidence":0.32}},"usage":{"input_tokens":324,"output_tokens":0}}
```

## Configuration

The gateway is configured via `config.yaml`. Copy `config/example.yaml` to `config.yaml` and modify it to your needs, or use one of the machine-specific configs from the `config/` directory.

### Config Details

- **`host`**: The address the gateway listens on.
- **`debug`**: Enables detailed request logging.
- **`auth_token`**: Required. Bearer token for every route except `/health`. Set it to a long random string; `""` explicitly disables auth (trusted-LAN only). API clients send `Authorization: Bearer <token>`; browsers authenticate once via `/app/<name>?token=<token>`. See [Security](#security).
- **`allowed_hosts`**: Required. Host headers the gateway answers as — exact names (`gem12`, case-insensitive, ports ignored when matching) or CIDR ranges (`192.168.50.0/24`) that accept any address in the range as the Host, so a whole home VLAN can be allowed without enumerating IPs. Requests with any other `Host` get 403 — this defeats DNS rebinding. `[]` disables the check (warns at startup on non-loopback binds).
- **`max_body_size`**: Required. Request-body limit, e.g. `64MB` (units B/KB/MB/GB, binary). Oversized bodies get 413.
- **`auto_unload`**: Idle duration, counted from the end of the last request, after which the active model is shut down to free VRAM (e.g. `2h`); a request still in flight is never cut off by it. The model is reloaded automatically on the next request. Should be equal to or greater than the longest `ready_timeout` to avoid unloading a model that is still starting up.
- **`drain_timeout`**: Maximum time to wait for active requests (e.g. streaming responses) to finish before forcing the current model to shut down during a model switch (e.g. `30s`). Increase this if long generations are being interrupted by model switches.
- **`models`**: Model configurations.
    - The key (e.g., `qwen-4-35b-a3b`) is the model name used in API requests.
    - **`kind`**: Optional. `api` (default) for OpenAI-style backends reached via `/v1/*`, `decision` for decision models (Cloudflare clef) reached via `/v1/systemone`, or `web` for backends with a browser UI that the gateway proxies in full once selected via `/app/<name>`.
    - **`command`**: Full command to run (as a multiline string, passed via `sh -c`). Line breaks are collapsed into spaces, so the whole block runs as a single command; quote any argument that contains spaces (e.g. `--chat-template-kwargs '{"enable_thinking": true}'`).
    - **`host`**: The `host:port` address the model will listen on.
    - **`ready_timeout`**: How long the gateway waits for the backend to become ready before failing the request.
    - **`image_chat`**: Optional, `kind: web` only. Lets chat clients use the model as a chat model that answers with an image — see [Image models in chat](#image-models-in-chat-image_chat).
    - **`health_endpoint`**: Optional readiness probe path; defaults to `/health` (llama-server). vLLM uses `/v1/models`, web apps (sd-server, ComfyUI) use `/` (their UI page).

> **Important**: The model backend port must differ from the gateway port. If they match, the gateway's health-check would hit itself (passing instantly) and the reverse-proxy would loop. The example config uses `:1234` for the gateway and `:1235` for all backends. Ensure the ports are different to avoid this.

### OpenCode language support

The bundled [`config/opencode/opencode.json`](config/opencode/opencode.json) configures LSP servers for Go, JavaScript/TypeScript, Vue, ESLint, Bash, YAML, and PHP. This gives OpenCode compiler-aware diagnostics, symbol navigation, references, completions, and formatting context. Each server declares its executable and file extensions explicitly. The Go configuration also enables `gopls`'s `staticcheck`, `nilness`, `shadow`, and `unusedparams` analyses.

Install the servers you need if they are not already available:

```bash
go install golang.org/x/tools/gopls@latest
npm install --global typescript typescript-language-server intelephense bash-language-server yaml-language-server @vue/language-server vscode-langservers-extracted
```
For JetBrains LSP, go to IDE Settings > MCP Server > Enabler MCP Server.

### Oh My Pi on a single-slot backend

Use the same scheduling settings in every Oh My Pi profile: disable asynchronous task agents and limit task concurrency to one. This makes the main agent wait for each delegated agent. Cap only the `network-gem12` provider at one in-flight request (including streamed responses); other providers are not request-capped.

[`config/omp/profiles/gem12/agent/config.yml`](config/omp/profiles/gem12/agent/config.yml) and [`config/omp/profiles/gem12/project/config.yml`](config/omp/profiles/gem12/project/config.yml) provide the reusable configuration. The roles match Pi's `network-gem12` subagent profile: all ride `qwen-4-35b-a3b` (which includes vision mmproj, so no role reloads the backend) and vary only the reasoning effort (`default:high`, `plan`/`slow:xhigh`, `task`/`smol`/`commit`/`vision:low`, `tiny:off`). Tool output spills to a file above 10 KB, compaction waits until 82% of the window (~588K tokens on the 716800-token model; replies are capped at `maxTokens: 32768`, so a reply at the trigger still fits inside 700K and parks cleanly), and stream timeouts are raised to 15 minutes to survive slow cold-cache prefill (following the "tuning a local coding agent" playbook).

### Oh My Pi reasoning levels

Qwen 4 (`qwen-4-35b-a3b`) accepts `reasoning_effort` of `low`, `high`, `xhigh`, or `off` (plus thinking fully off via `enable_thinking: false`), defaulting to `high`. The bundled [`config/omp/profiles/gem12/agent/models.yml`](config/omp/profiles/gem12/agent/models.yml) declares those exact levels and routes them through `chat_template_kwargs`, which llama-server merges over its startup `--chat-template-kwargs` per request.

### OpenCode on a single-slot backend

OpenCode has no built-in setting that caps concurrent subagents or requests, so the bundled [`config/opencode/plugins/gem12-serial-subagents.js`](config/opencode/plugins/gem12-serial-subagents.js) plugin hooks `subagent` tool execution to serialize `network-gem12` subagents strictly one at a time (waiting for each child session to finish before starting the next), while leaving other providers parallel. In [`config/opencode/opencode.json`](config/opencode/opencode.json), OpenCode falls back to `model: "network-gem12/muse-glimmer-1.5-30b#high"` and `default_agent: "glimmer-high"` when no last-selected session model/agent is set. Each primary agent stays homogeneous on its own model to avoid surprise single-GPU swaps: `glimmer-high` / `glimmer-xhigh` run same-model subagents serially on Glimmer (`240K` ctx, native GPU vision) and `qwen-4-high` / `qwen-4-xhigh` run same-model subagents serially on Qwen 4 (`700K` ctx, native GPU vision), with `permission.task.vision: ask` on all four. Cross-model delegation is strictly manual opt-in (gated by top-level `permission.task` = `"ask"`): `@qwen-4-scout` (`off` variant, fast read-only explorer), `@qwen-4-worker` (`high` variant, fast batched implementer), and `@glimmer-reviewer` (`high` variant, deep read-only reviewer/bug hunter). `qwen-4-low`, `qwen-4-instruct`, `qwen-4-scout`, `qwen-4-worker`, and `glimmer-reviewer` set `permission.task: deny`; all primary agents use `mode: "primary"` so other providers never spawn them automatically. `qwen-4-35b-a3b` exposes the 4 native Qwen 4 reasoning variants (`off`, `low`, `high`, `xhigh`) and `muse-glimmer-1.5-30b` exposes `low`, `medium`, `high`, `xhigh`. `small_model` is omitted so OpenCode's background `title` agent stays on the active session's provider instead of hitting `gem12` from other providers. Two OpenCode sessions (or OpenCode next to another client) at the same time still alternate requests on the one KV slot — keep to one active session.

### OpenCode compaction

OpenCode compacts when the token count reaches `context − min(output limit, 32000)` (`compaction.reserved` is omitted from the bundled config because OpenCode ignores it unless a model declares an input limit). The bundled config sets `limit.output: 32768` on both models, so compaction waits until ~214K tokens on `muse-glimmer-1.5-30b` (245760 context) and ~685K tokens on `qwen-4-35b-a3b` (716800 context) — leaving 32K reply room inside each zero-swap Basalt envelope.

### DeepSeek Harness (dsh)

[`scripts/client/install-dsh.sh`](scripts/client/install-dsh.sh) symlinks the `dsh` launcher ([`scripts/client/dsh`](scripts/client/dsh)) into `~/.local/bin` (it must come first on `PATH`) and seeds `~/.dsh/profiles/web/cordis.patch.yml` from the repo when missing. The harness itself runs through `npx`. `dsh update` refreshes the harness, regenerates the gem12 preset and mirrors the live patch back into `config/dsh`.

[`config/dsh/profiles/web/cordis.patch.yml`](config/dsh/profiles/web/cordis.patch.yml) mirrors the live `~/.dsh/profiles/web/cordis.patch.yml` patch layer. It configures the `llm-pi-ai` adapter with the same `network-gem12` route as the other clients, including the Qwen dialect: `thinkingFormat: chat-template` sends `enable_thinking` and `reasoning_effort` as `chat_template_kwargs` (with `omitWhenOff`, so the effort key disappears when thinking is off) with no per-level thinking budget cap (Qwen 4 handles effort levels natively), and `supportsDeveloperRole: false` plus `maxTokensField: max_tokens` keep the request bodies llama-server-native. The gateway is keyless on the trusted LAN, but pi-ai insists on some credential for OpenAI-compatible endpoints — a placeholder `Authorization` header satisfies it. Note that dsh's settings UI rewrites this file (dropping YAML comments) when you save model or general settings; re-sync from the repo copy afterwards. To start new sessions on the local eGPU instead of the DeepSeek account, enable the commented `agent-default-model` entry at the bottom of the model section.

The `web` profile (`dsh` or `dsh web`, port 3080) also carries a **gem12** agent preset, picked in the session's preset selector next to the stock Standard and Minimal modes; the stock `standard` preset stays untouched for the DeepSeek account. The preset is the setup for the single-slot backend (select `qwen-4-35b-a3b` in the model selector as well). The gateway queues requests one at a time, but two contexts taking turns on the one KV slot (a parent and its running child) miss the prefix cache on every turn, so the preset keeps a single context active. dsh 0.2.1-rc.2 subagents always return at once (there is no foreground mode) and the only concurrency cap, `maxActiveSubagents`, is host-wide — it would also limit the DeepSeek presets — so the preset's persona suffix instructs the model to delegate strictly one subagent at a time and, after starting it, to end its turn and wait for the completion notice (an instruction, not an enforced limit); `modelSelectionSettings: false` stops children from picking another model, and `workflow-ptc.maxConcurrentAgents: 1` caps workflow fan-out. Tool calls other than read-only ones already run exclusively in dsh, so no global parallel-call cap is needed. The stock `ptc` and `cordis` presets keep background subagents; do not use them with a local model. `dsh update` regenerates the preset from the installed `presets/standard.patch.yml`, carrying over the tuned `compaction-basic` block and the description and re-applying the delegation rewrites; it fails and restores the backup if those rows are no longer found. `dsh gem12` remains an alias of `dsh web`. dsh's proactive trigger is `floor(min(W × thresholdRatio, W − O − headroomTokens))` — `W` the model's context window, `O` its `maxTokens` (the output reserve). The stock ratio 0.8 and headroom 65536 compact at ~33K on a 131K window. The profile uses ratio 0.9, headroom 4096 and `maxTokens` 32768, which moves the trigger to ~645K (`645120`) on `qwen-4-35b-a3b` (716800); the summary call is capped at 32768 tokens (thinking included — a truncated summary is discarded, so the cap equals the output reserve), and a context-overflow error from the server still triggers one reactive compaction. Every 4096 tokens of `maxTokens` moves the trigger by the same amount — raise `maxTokens` first if large file writes get truncated. Preset plugin rows are not addressable by patch id (the loader patch map only indexes top-level rows, and the host-plane `compaction-basic` row is disabled by dsh-web-app), which is why the tuning rides on a full preset copy.

### Claude Code

[`config/claude`](config/claude) keeps the user-level Claude Code orchestration: `CLAUDE.md` (delegation and advisor rules), the `scout` / `implementer` / `implementer-pro` subagents (model and effort in each file's frontmatter) and the model keys of `settings.json` (`model: sonnet`, `effortLevel: high`, `advisorModel: opus`, `CLAUDE_CODE_SUBAGENT_MODEL: haiku`). [`scripts/client/install-claude.sh`](scripts/client/install-claude.sh) syncs them into `~/.claude` (`CLAUDE_CONFIG_DIR` overrides it): `CLAUDE.md` and agents are copied with a timestamped backup when they differ, `settings.json` is merged key by key so the rest of the live file survives. Only these files are managed — credentials (`.credentials.json`, `.claude.json`), sessions and plugins are never read; the repo must not hold secrets.

All harness configs live in this repo, each with a small sync script in `scripts/client/` (run as your normal user; a differing live file is kept as `.bak-<timestamp>`):

| Harness | Config | Sync | Live location |
|---|---|---|---|
| Claude Code | [`config/claude`](config/claude) | `install-claude.sh` | `~/.claude` (model keys of `settings.json` merged) |
| Pi | [`config/pi/agent`](config/pi/agent) | `install-pi.sh` (also installs Pi) | `~/.pi/agent` (`settings.json` merged) |
| Oh My Pi | [`config/omp`](config/omp) | `install-omp.sh` | `~/.omp` (`models.yml` copied, profile `config.yml` merged; the per-project overlay under `profiles/*/project/` is copied by hand to `<project>/.omp/config.yml`) |
| OpenCode | [`config/opencode`](config/opencode) | `install-opencode.sh` | `~/.config/opencode/opencode.json` and `plugins/` (merged/synced so live-only providers, agents, credentials, and plugins survive) |
| Antigravity | [`config/antigravity`](config/antigravity) | `install-antigravity.sh` | `~/.gemini/config/plugins/opencode-delegation/` (`plugin.json`, `mcp/server.py`, `mcp_config.json`, skill, `rules/AGENTS.md`) |
| dsh | [`config/dsh`](config/dsh) | `install-dsh.sh` | `~/.dsh/profiles/web` (seeded only; the live patch is the source of truth, `dsh update` mirrors it back) |

The scripts sync configuration only; installing the tools themselves is up to you (except Pi).

### Antigravity (`opencode-delegation` Plugin)

[`config/antigravity/plugins/opencode-delegation`](config/antigravity/plugins/opencode-delegation) packages the zero-dependency Python 3 stdio MCP server ([`server.py`](config/antigravity/plugins/opencode-delegation/mcp/server.py)), the [`opencode-delegation`](config/antigravity/plugins/opencode-delegation/skills/opencode-delegation/SKILL.md) skill, and [`rules/AGENTS.md`](config/antigravity/plugins/opencode-delegation/rules/AGENTS.md) as a single toggleable Antigravity plugin (enabling/disabling the plugin toggles the MCP server, skill, and routing rule together). When enabled, Antigravity automatically spawns the stdio MCP server whenever Antigravity starts (no separate boot daemon is needed).

- **Routing discipline**: Prefer `opencode_scout` over Antigravity's built-in `research` subagent for multi-file codebase scouting/exploration (3+ files); delegate simpler, well-specified coding/test-fix loops to `opencode_execute` only with comprehensive, detailed, self-contained instructions. Calls run strictly sequentially via `opencode run --standalone --archived`, serialized across tabs by `/tmp/ag-opencode-local.lock` (`flock`) with per-workspace session persistence in `~/.cache/ag-opencode-mcp/sessions.json`.
- **Model & agent configuration**: Controlled via environment variables in `mcp_config.json` without modifying `opencode.json`. `install-antigravity.sh` defaults to `gem12` Qwen 4 (`OPENCODE_MODEL=network-gem12/qwen-4-35b-a3b#high` for execute, `OPENCODE_SCOUT_MODEL=network-gem12/qwen-4-35b-a3b#off` for fast read-only scouting) and `OPENCODE_HEALTH_URL=http://192.168.50.103:1234/health` (optional `OPENCODE_EXECUTE_AGENT`, `OPENCODE_SCOUT_AGENT`).
- **Healthcheck & offline fallback**: Checks `OPENCODE_HEALTH_URL` (HTTP GET, 1.5s timeout) or automatically TCP-probes private/LAN `baseURL` providers in `opencode.json`. Unreachable backends fail fast with `BACKEND_UNREACHABLE` so Antigravity falls back immediately to its native tools.
- **Usage log**: Every `opencode_execute` and `opencode_scout` call appends a compact record to `~/.cache/ag-opencode-mcp/usage.jsonl` (`opencode_session_status` prints Today / Last 7d totals; run `python3 ~/.gemini/config/plugins/opencode-delegation/mcp/server.py --stats [--days N|--all] [--json]` for full MCP-only stats).
- **Installer**: [`scripts/client/install-antigravity.sh`](scripts/client/install-antigravity.sh) syncs the plugin into `~/.gemini/config/plugins/opencode-delegation/` (using absolute `python3` and `opencode` paths) and cleanly migrates any older loose global install.

### Pi

[Pi](https://pi.dev) (`pi`) is the agent to use where [Oh My Pi](#oh-my-pi-on-a-single-slot-backend) is not supported — notably [T3 Code](https://github.com/pingdotgg/t3code), whose Pi provider runs `pi --mode rpc` and rejects `omp` (omp ends turns with `session_settled`, T3 Code waits for Pi's `agent_settled`). [`scripts/client/install-pi.sh`](scripts/client/install-pi.sh) installs Pi (the official installer, or `pi update` with `PI_UPDATE=1`) and syncs [`config/pi/agent`](config/pi/agent) into `~/.pi/agent`; re-run it after editing the repo files, and with `PI_UPDATE=1` to upgrade Pi itself.

```bash
./scripts/client/install-pi.sh
```

| Piece | What it does |
|---|---|
| `models.json` | `network-gem12` provider with the same model as the other clients. The Qwen dialect uses `thinkingFormat: chat-template`: `enable_thinking` and `reasoning_effort` ride `chat_template_kwargs` (the effort key is omitted when thinking is off) and `thinkingLevelMap` maps the levels the Qwen 4 template accepts (`off`/`low`/`high`/`xhigh`), with no per-level thinking budget caps (`maxTokens: 32768`). The gateway is keyless, so `apiKey` is a placeholder that only makes the models selectable. Models live in `models.json`, not in an extension, because T3 Code's background text generation starts Pi with `--no-extensions`. |
| `settings.json` | Disables Pi's built-in llama.cpp extension (`/llama`; the gateway manages the backends) and starts on `network-gem12/qwen-4-35b-a3b` at `high` effort. `compaction.reserveTokens` equals the 32768-token reply cap (compaction at ~684K tokens on the 716800-token model); HTTP idle and provider timeouts are raised for slow cold-cache prefills. The installer merges it into the live file (Pi's own keys survive, a `.bak-<timestamp>` copy is kept) and adds the folders in `PI_SKILL_DIRS=a:b` to its `skills` list (opt-in; a re-run never removes entries, edit `settings.json` for that). |
| Skills | Native: every `SKILL.md` under the registered skill folders, `~/.pi/agent/skills`, `~/.agents/skills` and the project's `.pi/skills` / `.agents/skills`; `/skill:<name>` forces one. Put skills shared by all your agents in `~/.agents/skills/<name>/SKILL.md`: Pi, omp, opencode and dsh all read that folder natively, so no per-tool config is needed. |
| Subagents | `extensions/subagent` (Pi's example extension with per-profile roles): the `subagent` tool runs one agent (`scout`, `planner`, `reviewer`, `worker`, `vision`, `instruct` in `agents/`), a `tasks` array in parallel, or a `chain`. [`subagent-roles.json`](config/pi/agent/subagent-roles.json) decides **which model and effort each agent gets and how many run at once**, per *active* model — in the terminal and in T3 Code alike, since both start Pi on the model you picked. Keys are merged from least to most specific: `"*"` → `"<provider>"` → `"<provider>/<id>"` → `"<provider>/<id>:<thinking>"`. A profile holds `maxParallel` and one entry per agent: `"inherit"` (parent's model and effort), `":low"` (parent's model, other effort) or `"provider/id[:level]"`; an agent with no entry uses its frontmatter, else inherits. Shipped profiles: `*` → `maxParallel: 10`; **`network-gem12`** → `maxParallel: 1` and every role on the *active* Qwen (`scout` and `vision` low, `planner` xhigh, `reviewer` high, `instruct` thinking off, `worker` inherits), so no role swaps the backend; **`openrouter`** → a cheap GLM Flash + DeepSeek Flash combo (scout low, planner and reviewer max on `~z-ai/glm-flash-latest`; worker high and instruct low on `~deepseek/deepseek-flash-latest`; vision low on GLM Flash), with Anthropic overrides when the main model is Opus 5.5 (Haiku scout and instruct, Opus-high planner, Sonnet reviewer and worker), Sonnet 5.5 (Haiku scout and instruct, Opus-medium planner and reviewer) or Haiku 5.5 (Sonnet planner and reviewer, Haiku vision). The role file is read on every call; Pi clamps an effort the model does not offer to the nearest one it does (e.g. no "off" on Opus/Sonnet 5.5). Children cannot spawn subagents and skip the memory and restore extensions (`PI_SUBAGENT`). Workflow prompts: `/implement`, `/scout-and-plan`, `/implement-and-review`. The tool keeps the `details.results[]` shape T3 Code reads to show subagents. In T3 threads the model may reach for T3's own `delegate_task` instead; if it does, tell it in memory/`AGENTS.md` to use `subagent` for in-session helpers. |
| Vision fallback | `extensions/vision`: when the active model cannot read images (Pi would silently replace them with an "image omitted" note), images attached to a prompt and images returned by tools (`read`, browser screenshots in T3 Code, MCP tools) are described by the `vision` subagent and handed to the model as text. It is a no-op on vision-capable models (such as `qwen-4-35b-a3b` with mmproj) or without a `vision` agent. Descriptions run one at a time. |
| Memory | `extensions/memory`: `~/.pi/agent/memories/<project>/MEMORY.md` and `GLOBAL.md`, plus omp's `memory_summary.md` for the same project (read-only), injected into the system prompt **once per session** so the backend's KV prefix stays warm. The `memory_add` tool appends a deduplicated bullet under a topic heading; it takes effect next session. Edit the files directly to correct or remove entries. |
| Restore | `extensions/restore`: resuming a session (`pi -c`, `--resume`, or a client reopening a thread) that ended mid-turn adds a one-time note to the next prompt — check the actual state, do not repeat side effects, finish the unfinished work. `/restore` sends that continuation as its own prompt. Unlike `omp --restore` there is nothing to re-attach: subagents run inside a tool call and are simply re-run by the continued turn. |

Compared with omp, Pi has no per-role model/effort table, no plan mode or per-provider in-flight cap, and no `--profile`; keep to one active Pi session (a second one alternates on the one KV slot), and use `PI_CODING_AGENT_DIR` for separate setups. All extensions avoid dialogs and custom UI so they work under `--mode rpc` in T3 Code. T3 Code also runs background text generation (titles, commit messages) in a separate `pi --no-extensions` process with its own model setting: use a cloud provider there or rely on Basalt's conversation cache to park and restore the active session around short side requests.

## Endpoints

| Path | Method | Purpose |
|---|---|---|
| `/` | GET | Landing page (lists apps & models) — or the selected web app's UI when its cookie is present |
| `/app/<name>` | GET | Pin the browser to a `kind: web` model (sets a cookie, redirects to `/`); `/app/` unpins |
| `/v1/chat/completions` | POST | Proxy request (supports model switching) |
| `/v1/completions` | POST | Legacy proxy request (supports model switching) |
| `/v1/messages`, `/v1/messages/count_tokens` | POST | Anthropic Messages API, served by llama-server (supports model switching) |
| `/v1/responses` | POST | OpenAI Responses API, served by llama-server (supports model switching) |
| `/v1/systemone` | POST | Proxy decision request to a `kind: decision` model (supports model switching) |
| `/v1/images/generations` | POST | Proxy image-generation request (supports model switching) |
| `/v1/images/edits` | POST | Proxy image-edit request — JSON or `multipart/form-data` with a `model` field (supports model switching) |
| `/v1/models` | GET | List available **API** and **decision** models, plus web apps flagged `image_chat` (other web apps are excluded — they are browser-only via `/app/<name>`) |
| `/health` | GET | Gateway health check (always answers for the gateway itself, never for an app) |

### Request handling

- **Serialization**: Proxied requests (`/v1/chat/completions`, `/v1/completions`, `/v1/messages`, `/v1/responses`, `/v1/systemone`, `/v1/images/*`) hold a single slot: the next request is not forwarded until the previous response (including SSE streams) has finished. Clients that disconnect while queued are dropped.
- **Web apps bypass the slot**: browser traffic to a `kind: web` backend is not serialized (UI assets and polls are concurrent-safe, and an open websocket must never block API generation). Websocket connections do keep the auto-unload timer reset while open, but they do not block model switches.
- **Shared single slot**: there is still only one loaded backend at a time. A chat request switches away from a running image app (killing it mid-generation) and vice versa — keep `drain_timeout` in mind.
- **Anthropic clients**: point them at the gateway with `ANTHROPIC_BASE_URL=http://<gateway>:1234` and `ANTHROPIC_AUTH_TOKEN=<auth_token>` (sent as a Bearer token; `x-api-key` is not accepted). The `model` field must be a gateway model name.
- **Transparency**: Request bodies are proxied untouched. The gateway does not rewrite model-specific parameters — clients are expected to send values the backend chat template supports (e.g. Qwen 4 GGUF templates only accept `reasoning_effort` of `xhigh`, `high`, `low`, or `off`; see [`config/omp/`](config/omp/) for a client setup that matches).

## Security

The gateway is built for a **trusted home LAN** behind a router firewall. There are no user accounts — one shared token gates everything, and three config fields control the posture.

- **`auth_token`** — when set, every request needs `Authorization: Bearer <token>` (curl, opencode, Open WebUI's server-side client) or the browser auth cookie. `/health` is exempt: it answers with static JSON only, which is what uptime monitors and tunnel health probes expect. Browsers authenticate once — open `http://<host>:1234/app/<name>?token=<auth_token>`; the gateway sets an `HttpOnly` cookie (plus `Secure` behind HTTPS) and redirects, and the web apps then work with no per-request headers. `/app/` clears both cookies. The `?token=` URL lands in browser history — prefer a bookmark with the token, or re-launch after clearing it. Cross-site app launches (`Sec-Fetch-Site: cross-site`) are rejected, so random web pages can't trigger model loads.
- **`allowed_hosts`** — requests whose `Host` header doesn't match the list get 403. Without this, a malicious page can use [DNS rebinding](https://en.wikipedia.org/wiki/DNS_rebinding) to rebind its own domain to the gateway's IP and gain same-origin access to everything, including the proxied web-app UIs. Entries are exact names you address the gateway by (`localhost`, `gem12`) or CIDR ranges — `192.168.50.0/24` accepts any IP in that range as the Host, so a whole home VLAN works without enumerating addresses. (This matches the address in the URL, not the connecting client — client access control stays with your firewall and `auth_token`.) CIDR entries only match IP-literal hosts; name-based access uses exact entries. Behind a tunnel add the public hostname.
- **`max_body_size`** — request-body cap so a single huge upload can't exhaust memory. Applies to the API routes and to proxied web-app uploads alike.

With `auth_token: ""` anyone who can reach the port can run models and open the apps — a deliberate choice for the LAN, but it also means any page open in your browser can fire cross-site requests at the gateway (spend GPU, switch models). The startup log warns about both disabled checks when the bind address isn't loopback-only.

Enabling the token means every API client needs it: opencode/omp provider configs (`api_key`), Pi's `apiKey` in `models.json`, and Open WebUI — its installer reads `auth_token` from `/etc/llm-gateway/config.yaml` automatically; re-run the installer after changing the token.

The bundled configs never pass llama-server's `--tools`/`--agent`: they expose a file read/write API (`/tools`) on the backend port, which no harness here needs.

Other hardening in the box: the systemd units run the gateway as a regular user under `NoNewPrivileges`, `ProtectSystem=full`, `PrivateTmp`, an empty capability set, and a device allowlist; the installer writes the config and Open WebUI's secret key with `0600` permissions (secrets live in a 0600 `EnvironmentFile`, never in the world-readable unit file); the installer scripts pin and checksum the binaries they download. Deliberate non-goals: per-user identity, rate limiting, IP allowlists (they break behind proxies and introduce `X-Forwarded-For` trust — which is why that header is never used for auth decisions), and built-in TLS.

### Behind a reverse proxy or tunnel

The gateway speaks plain HTTP; TLS terminates at the proxy. For hostname or tunnel exposure: set a strong `auth_token`, add the public hostname to `allowed_hosts`, and proxy as usual — keep the `Host` header, don't buffer SSE, and raise read timeouts for long model loads:

Caddy:

```
gem12.example.com {
	reverse_proxy 127.0.0.1:1234
}
```

nginx:

```nginx
location / {
	proxy_pass http://127.0.0.1:1234;
	proxy_set_header Host $host;
	proxy_http_version 1.1;
	proxy_set_header Upgrade $http_upgrade;    # websockets
	proxy_set_header Connection "upgrade";
	proxy_set_header X-Forwarded-Proto https;  # enables Secure cookies
	proxy_buffering off;                       # SSE streaming
	proxy_read_timeout 2h;                     # long model loads
}
```

Cloudflare Tunnel and Tailscale Funnel work the same way — add the public hostname (`machine.tailnet.ts.net`, `gem12.example.com`, …) to `allowed_hosts`. Behind a tunnel the token is effectively mandatory: the tunnel is the public internet.

## Installation

### Pre-built binaries

Download the latest release zip from the [GitHub Releases page](https://github.com/hranicka/llm-gateway/releases). It contains the `llm-gateway` binary alongside example configs.

```bash
wget https://github.com/hranicka/llm-gateway/releases/latest/download/llm-gateway.zip
unzip llm-gateway.zip
chmod +x llm-gateway
./llm-gateway
```

### Build from source

The gateway itself is self-contained. You only need a compatible backend (e.g., [`llama-server`](https://github.com/ggerganov/llama.cpp/tree/master/examples/server)) configured in `config.yaml` to proxy requests to.

> **Note**: The gateway spawns whatever process you put in the `command` field — it is **backend-agnostic**. See below for supported backends. For a basic template see [`config/example.yaml`](config/example.yaml), or the ready-to-use configs in [`config/`](config/).

### Supported Backends

| Backend | Best for | Install |
|---|---|---|
| [`llama-server`](https://github.com/ggml-org/llama.cpp/tree/master/examples/server) | GGUF chat models, ROCm (AMD iGPU), decision models (`/v1/systemone`) | [`scripts/server/install-llama.sh`](scripts/server/install-llama.sh) |
| [`Basalt`](https://github.com/jesdga95/basalt) | NVIDIA Blackwell (`sm_120`) sparse MoE (`Qwen4-35B-A3B` NVFP4) across 16 GB VRAM + RAM + NVMe with DFlash 2, GPU dynamic vision & elastic KV | [`scripts/server/install-basalt.sh`](scripts/server/install-basalt.sh) |
| [`vllm serve`](https://docs.vllm.ai/en/latest/) | True NVFP4/BF16 safetensors, fp8 KV cache up to 131K ctx on NVIDIA | [`scripts/server/install-vllm-globally.sh`](scripts/server/install-vllm-globally.sh) |
| [`sd-server`](https://github.com/leejet/stable-diffusion.cpp) (stable-diffusion.cpp) | Image generation/editing from GGUF diffusion models, embedded web UI, OpenAI-images API | [`scripts/server/install-qwen-image-sdcpp.sh`](scripts/server/install-qwen-image-sdcpp.sh) |
| [`ComfyUI`](https://github.com/comfyanonymous/ComfyUI) | Graph-based image workflows, custom nodes | [`scripts/server/install-comfyui.sh`](scripts/server/install-comfyui.sh) |

**Choosing a backend:**

- **GGUF (llama-server):** Faster cold-start loads (~10 s), lower VRAM overhead during loading, supports ROCm/Vulkan/iGPU, decision models (`/v1/systemone`), and speculative decoding. Models are downloaded automatically from HuggingFace by `--hf`/`-hf` flag.
- **Basalt:** Blackwell (`sm_120`) engine for sparse MoE models exceeding 16 GB VRAM (`Qwen4-35B-A3B-NVFP4.basalt`). Keeps hot experts and recent `int8` KV cells resident in VRAM (`--kv-resident`), spills cold experts to RAM with adaptive swap overlap, streams `IQ4_NL` PLE tables directly from NVMe (`--ple-io direct`, keeping ~3.5 GiB RAM free at `512K`), runs DFlash 2 speculative decoding, and handles images/video via `--vision dynamic` with zero rest VRAM overhead (~3.2×–3.75× faster long prefill and +25–39% faster decode than Strata on `gem12`).
- **vLLM:** True NVFP4 and BF16 precision for safetensors models — no GGUF conversion quality loss. Ships its own CUDA runtime so it works alongside llama.cpp without conflicts. Supports fp8 KV cache with 131K context length even on 16 GB VRAM. Requires NVIDIA GPU with Open Kernel Modules and ≥ 8 GB VRAM for ~12 B parameter models. Cold-start is slower (~60–90 s loading safetensors into VRAM).
- **sd-server (images):** A single llama.cpp-style C++ binary — no Python, no torch. Serves GGUF diffusion models (Qwen-Image-2.1, and more), loads in seconds, ships an embedded web UI, and exposes both OpenAI-compatible (`/v1/images/generations`) and A1111-style (`/sdapi/v1/`) APIs.
- **ComfyUI:** The heavyweight option — Python + torch, graph workflows, huge node ecosystem. Use it when you need custom workflows (multi-step pipelines, ControlNet, LoRAs); use sd-server for simple prompt→image with GGUF quantization. For GGUF in ComfyUI install the [`leejet/ComfyUI-GGUF`](https://github.com/leejet/ComfyUI-GGUF) custom node (successor of the unmaintained city96 fork).

> **Running both backends concurrently:** The gateway creates one backend process per model, each listening on its own `host:port`. Different models can use different backends (e.g. llama-server for some models, Basalt or vllm for others) — they simply share whatever ports you assign in their respective configs.

### Installation notes for Basalt

Run [`scripts/server/install-basalt.sh`](scripts/server/install-basalt.sh) as your normal gateway user (never `sudo` — Basalt installs under `~/basalt`):

```bash
./scripts/server/install-basalt.sh
```

It unpacks Basalt (`v0.8.0+`, `.venv` via `uv sync`), ensures CUDA 13 `libcublas.so.13` / `libcublasLt.so.13` exist (system loader or fetched into `~/basalt/lib/`), downloads `jesdga/Qwen4-35B-A3B-Basalt` (`Qwen4-35B-A3B-NVFP4.basalt`, `32.02 GiB`, embedding the `IQ4_NL` PLE table, vision tower, and DFlash 2 drafter), and writes + validates `~/.config/llm-gateway/basalt-qwen-4-35b-a3b.json` with `716,800` (`700K`) context, `--kv int8`, `--kv-resident 24576`, `--ple-io direct`, `--vision dynamic`, `max-running: 1`, RAM+NVMe disk conversation cache (`4096 MiB` RAM / `12288 MiB` disk / `512 MiB` free floor), and `health-loading: 503`. The gateway sets `LD_LIBRARY_PATH="$HOME/basalt/lib..."` and runs `basalt serve` in the foreground on port `1235` (`/v1/chat/completions`, `/v1/messages`, `/v1/responses`).

#### Measured benchmarks on `gem12` (RTX 5060 Ti 16 GB OCuLink + 32 GB RAM, `--kv int8`)

| Metric | **Basalt `0.8.0` `NVFP4` (`512K`, default)** | Basalt `0.8.0` `NVFP4` (`384K`) | Basalt `0.8.0` `NVFP4` (`240K`) | Strata `0.2.33` `GSQ-RCO-Q4_K_S` (`240K`) | Strata `0.2.31` `UD-IQ4_XS` (`256K`) |
|---|---|---|---|---|---|
| **Weights / Draft / Vision** | **`32.0 GiB` / DFlash 2 / GPU dynamic** | `32.0 GiB` / DFlash 2 / GPU dynamic | `32.0 GiB` / DFlash 2 / GPU dynamic | `~37 GB` / `blk.40` MTP / CPU sidecar | `~35 GB` / `q4_0` MTP / CPU sidecar |
| **VRAM Experts** | **`62%` (`10.5 GiB`)** | **`63%` (`10.7 GiB`)** | **`68%` (`11.4 GiB`)** | `65.5%` (`6,705/10,240`) | `65.3%` (`6,684/10,240`) |
| **RAM Avail & Swap (`VmSwap`)** | **`3,536–3,743 MiB` (`0 kB` swap)** | **`4,670–4,881 MiB` (`0 kB` swap)** | **`6,032–8,966 MiB` (`0 kB` swap)** | `1,360–1,375 MiB` (`0 kB` swap) | `1,260 MiB` (`0 kB` swap) |
| **Prose / 5.3K Code / Think High (`tg`)** | `143.7` / `185.2` / **`203.3 t/s`** | `155.2` / `188.4` / `191.0 t/s` | `159.2` / **`207.2`** / `202.0 t/s` | `126.6` / `149.4` / `152.1 t/s` | `138.1` / `162.2` / `170.1 t/s` |
| **5.3K Code Prefill (`pp`)** | `3,409 t/s` | `3,884 t/s` | **`5,063 t/s`** | `2,355 t/s` | `2,328 t/s` |
| **Full-Context Cold Prefill / Wall / `tg`** | **`7,003 t/s` (`70.3 s`) / `132.5 t/s`** (`488.8K`) | **`7,462 t/s` (`49.6 s`) / `162.4 t/s`** (`367.7K`) | **`8,289 t/s` (`28.4 s`) / `146.7 t/s`** (`231.4K`) | `2,213 t/s` (`105.1 s`) / `126.4 t/s` (`231.4K`) | `2,096 t/s` (`117.8 s`) / `132.3 t/s` (`246.6K`) |
| **Long → 5.3K → Resume Switch** | `1.97 s` disk park → **`2.50 s` TTFT** (`99.98%` hit, `176.9 t/s`) | `2.07 s` disk park → **`1.94 s` TTFT** (`99.97%` hit, `159.8 t/s`) | `1.28 s` RAM park → **`0.896 s` TTFT** (`99.98%` hit, `186.4 t/s`) | `1.25 s` park → **`0.651 s` TTFT** (`99.98%` hit, `157.0 t/s`) | `1.32 s` park → `1.005 s` TTFT (`150.1 t/s`) |
| **Vision (640×360 OCR+shapes+math)** | **PASS in `1.203 s`** (`315.2 t/s`, `+6 MiB` VRAM) | **PASS in `1.184 s`** (`319.9 t/s`, `+10 MiB` VRAM) | **PASS in `1.133 s`** (`304.1 t/s`, `+10 MiB` VRAM) | PASS in `1.990 s` (`140.7 t/s`) | — |
| **20-Task Coding/Bug/Arch (`high`)** | — | — | **`15 / 20` (`135 / 145`, `93.1%`, `15.6 m`, `224.1 t/s` med)** | `14 / 20` (`128 / 145`, `88.3%`, `20.4 m`) | `13 / 20` (`108 / 141`, `76.6%`, `19.1 m`) |

- **Why `512K` (`524,288`) + `max-running: 1` is the default on `gem12`:** Switching from Strata to Basalt `NVFP4` gives `~3.2×–3.75×` faster cold prefill (`488.8K` prefill finishes in `70.3 s` vs `105.1 s` for `231.4K` on Strata), `+25–39%` faster decode, GPU `--vision dynamic` (plus video), `+4.8 pp` higher coding accuracy (`93.1%` vs `88.3%`), and `512K` context with `~3.5 GiB` RAM headroom and `0 kB` swap (`384K` frees an extra `~1.1 GiB` RAM if needed via `BASALT_CONTEXT=393216`; `700K` / `716,800` also fits via `basalt --gpu-plan` with `~3.3 GB` spare RAM, while `1M` exceeds 32 GB RAM at `--kv int8`). Testing `--max-running 2` (measured at `384K`) dropped VRAM experts (`63% → 58%`), slowed solo prefill `-31%` (`2,663 t/s`) and vision `3.3×` (`3.88 s`), yielded **lower** aggregate decode across 2× 4K agents (`167.4 t/s` total vs `~188–191 t/s` serially at `max-running: 1`), and pushed `550 MiB` `VmSwap` (`+650 MiB` OS swap) during mixed `96K + 4K` concurrency — so `max-running: 1` and serial client subagent rules remain in force.

### Secondary model on `gem12`: `muse-glimmer-1.5-30b` (Basalt `v0.11.0`, `STQ 3.00bpw-Attn3.50`, `240K` `int8` KV + GPU vision)

[`florian862-art/Muse-Glimmer-1.5-30B-STQ-Basalt`](https://huggingface.co/florian862-art/Muse-Glimmer-1.5-30B-STQ-Basalt) (`Muse-Glimmer-1.5-30B-STQ-3.00bpw-Attn3.50.basalt`, `13.86 GiB` disk / `10.47 GiB` text + `1.74 GiB` DFlash-2 + `1.61 GiB` ViT-G/14 staged in RAM via `--vision dynamic`, FFmpeg 6 video enabled) runs alongside `qwen-4-35b-a3b` on `gem12` via **Basalt `v0.11.0`** (PR `#3637`, `~/.config/llm-gateway/basalt-muse-glimmer-1.5-30b.json`, `245,760` / `240K` ctx, `--kv int8`, `--spec 16`, `--vram-reserve-mib 128`, RAM+NVMe disk conversation cache). It replaced `llama-server` + `ISTA-DASLab` `IQ3_XXS` after nearly doubling decode speed and setting a new high score on the 20-task suite:

| Metric (`gem12`, `--kv int8`/`q8_0`, `0` swap) | `qwen-4-35b-a3b` (Basalt `NVFP4`, `700K`*) | **`muse-glimmer-1.5-30b` (Basalt `STQ 3.00bpw`, `240K`)** | *Prev: `ISTA IQ3_XXS` (`llama.cpp` `256K`)* |
|---|---|---|---|
| **VRAM / RAM free / `VmSwap`** | `15,268 MiB` / `3.5–3.7 GiB` / `0 kB` | **`14,262–15,358 MiB` / `23.8–26.3 GiB` / `0 kB`** | `14,360 MiB` / `27.0 GiB` / `0 kB` |
| **Cold start** | ~15–20 s | **`7 s`** | `8 s` |
| **Prose / 5.1K / Think `high` (`tg`)** | `143.7` / `185.2` / `203.3 t/s` | **`103.0` / `109.4` / `127.9 t/s`** | `50.8` / `62.4` / `60.8 t/s` |
| **5.1K Code Prefill (`pp`)** | `3,408.7 t/s` | **`1,248.5 t/s`** | `966.7 t/s` |
| **Long cold prefill / decode** | `7,002.5 t/s` (`489K`) / `132.5 t/s` | **`812.9 t/s` (`213K`, `262 s`) / `78.8 t/s`** | `689.9 t/s` (`213K`, `308 s`) / `56.5 t/s` |
| **Long → 5.1K → Resume switch** | `2.50 s` TTFT (`99.98%` hit) | **`3.04 s` wall (`212,874/212,916` = `99.98%` hit)** | — |
| **Vision (640×360 OCR+shapes)** | `1.203 s` GPU (`+6 MiB`) | **`3.895 s` GPU (`100.1 t/s`, `0 MiB` leak)** | CPU `mmproj` |
| **20-task coding/bug/arch (`high`)** | `15/20` (`135/145` = `93.1%`, `15.6 m`, `193.3K` tok) | **`16/20` (`141/145` = `97.2%`, `27.4 m`, `150.0K` tok)** | `16/20` (`133/145` = `91.7%`, `49.3 m`, `147.8K` tok) |
| **Coding (`T1–T8, C1–C4`)** | `8/12` (`89/98`, `8.5 m`) | **`9/12` (`95/98`, `16.8 m`)** | `9/12` (`88/98`, `30.6 m`) |
| **Bug Hunt (`B1–B4`)** | `3/4` (`19/20`, `1.7 m`) | **`4/4` (`20/20`, `4.4 m`)** | `4/4` (`20/20`, `9.3 m`) |
| **Arch / RCA (`A1–A4`)** | **`4/4` (`27/27`, `5.3 m`, `61.4K` tok)** | `3/4` (`26/27`, `6.1 m`, **`28.6K` tok**) | `3/4` (`25/27`, `9.5 m`, `24.4K` tok) |

- *\*Qwen4 speed/coding baseline measured at `512K`/`240K` on Basalt `0.8.0`; `700K` (`716,800`) validated with `basalt --gpu-plan` (`~3.3 GB` spare RAM, `0` swap).*
- **Client workflow modes** (`config/opencode/opencode.json`, `config/pi/agent/`, `config/omp/agent/models.yml`, `config/dsh/profiles/web/cordis.patch.yml`):
  1. **Glimmer standalone (OpenCode default: `glimmer-high` / `glimmer-xhigh`):** stays 100% on `muse-glimmer-1.5-30b` (`240K` ctx, GPU vision, `low`/`medium`/`high`/`xhigh`, zero GPU swaps; manual opt-in `@qwen-4-scout` / `@qwen-4-worker` gated by `ask`).
  2. **Qwen4 standalone (Pi/OMP/DSH default; OpenCode `qwen-4-high` / `qwen-4-xhigh` / `qwen-4-low` / `qwen-4-instruct`):** stays 100% on `qwen-4-35b-a3b` (`700K` ctx, GPU vision, fastest daily driver; manual opt-in `@glimmer-reviewer` gated by `ask`).
  3. **Pi phased orchestrator prompt (`config/pi/agent/prompts/glimmer-orchestrate.md`):** optional manual Pi workflow when you explicitly want Glimmer to plan/review around a batched Qwen4 pass.

### SSD wear hygiene (QLC NVMe hosts like `gem12`)

`gem12` runs on a **Crucial P3 Plus 1 TB QLC NVMe (`220 TBW`)** with `32 GB` RAM. To keep steady-state SSD writes near zero without hurting context size or speed:

- **Basalt disk conversation cache split:**
  - **`qwen-4-35b-a3b`: `conversation-cache-disk-mib: 0`** (enforced by [`scripts/server/install-basalt.sh`](scripts/server/install-basalt.sh)). At `700K` ctx only `~3.3 GiB` host RAM remains free, so Basalt's `auto` park mode otherwise streams snapshots to NVMe between almost every turn (`5–10+ GiB/session`). Disabling Qwen4's disk tier eliminates that wear and removes `~0.3–1.0 s` between-turn write pauses; intra-session parking stays in RAM (`4096 MiB`) and Qwen4 cold-prefills `100K` in `~15–20 s`. Avoid `--kv-disk DIR` on QLC drives for the same reason.
  - **`muse-glimmer-1.5-30b`: keep `conversation-cache-disk-mib: 12288`.** Glimmer leaves `~24 GiB` RAM free, so active subagent switching stays in RAM (`0` between-request disk writes) and NVMe is only touched on exit/eviction — saving `2–4 min` of cold prefill after a model swap or restart.
- **Gateway logging:** [`config/gem12gpu.yaml`](config/gem12gpu.yaml) sets `debug: false` so `llm-gateway` does not write every 2 s `[server] live` line to `journald`.
- **Reproducible Linux host tuning (Ubuntu / `ext4`, `32 GB` RAM + QLC NVMe):**
  - Keep weekly `fstrim.timer` enabled (avoid continuous `discard` mount option on QLC).
  - Add `noatime` to `/` in `/etc/fstab` and mount `/tmp` as a **small capped** `tmpfs` (`size=2G` — never un-capped, so `/tmp` cannot steal Qwen4's `3.3 GiB` RAM margin).
  - Cap `systemd-journald` (`SystemMaxUse=200M`, `SyncIntervalSec=5m`).
  - Set `vm.swappiness=1` and keep swap at `0 B` used. **Skip large `zram` (`16–24 GB`)** on `32 GB` RAM hosts running Qwen4 `700K`, because Qwen4 pins `~27 GiB` RAM and aggressive `zram` steals RAM headroom.
  - Check wear periodically with `sudo nvme smart-log /dev/nvme0` (`nvme-cli`).

### Installation notes for vLLM

The vLLM installer (`scripts/server/install-vllm-globally.sh`) creates a uv-managed venv at `/opt/vllm/venv` with torch + vLLM (pinned to CUDA 13.0 wheels for Blackwell support) and symlinks `vllm` into `/usr/local/bin`. PyTorch ships its own CUDA runtime (cu130) — it does not conflict with the system `cuda-toolkit-12`. The `nvidia-cuda-nvcc` package is also installed: NVFP4 models on Blackwell (sm_120) require FlashInfer to JIT-compile FP4 CUTLASS kernels at first run, which needs `nvcc`. The wrapper at `/usr/local/bin/vllm` sets `CUDA_HOME` and `PATH` so FlashInfer finds nvcc automatically. vLLM auto-detects the compressed-tensors quantization format from the model's `config.json` so no explicit `--quantization` flag is required — only `--kv-cache-dtype fp8` is passed explicitly to enable 8-bit KV cache for long context (131K on 16 GB VRAM). vllm serve exposes OpenAI-compatible API endpoints (`/v1/chat/completions`, `/v1/models`) which the gateway proxies transparently.

> **Model naming:** Use `--served-model-name <gateway-model-name>` in the vLLM command so the `model` field in API requests matches the gateway's model key. This is the vLLM equivalent of llama-server's `--alias` flag. Without it, clients must send the full HuggingFace repo name (e.g. `unsloth/gemma-4-12b-it-NVFP4`) as the model field.

## Image generation & editing: Qwen-Image-2.1 on 16 GB VRAM

llama.cpp cannot run diffusion/image models — but [stable-diffusion.cpp](https://github.com/leejet/stable-diffusion.cpp) can, and its `sd-server` is the same kind of lean native binary the gateway is built around. [Qwen-Image-2.1](https://huggingface.co/Qwen/Qwen-Image-2.1) is a **7B** DiT (its 2025 predecessor was 20B), does both text-to-image **and** image editing (up to 10 reference images), and natively outputs RGBA.

Weights on the gem12 (8845HS + 32 GB RAM + RTX 5060 Ti 16 GB eGPU):

| Component | File | Size |
|---|---|---|
| Diffusion model, 40-step base (official weights, GGUF Q6_K_XL) | [`unsloth/Qwen-Image-2.1-GGUF`](https://huggingface.co/unsloth/Qwen-Image-2.1-GGUF) | 6.7 GB |
| Diffusion model, Turbo (official weights, GGUF Q6_K_XL) | [`unsloth/Qwen-Image-2.1-Turbo-GGUF`](https://huggingface.co/unsloth/Qwen-Image-2.1-Turbo-GGUF) | 6.7 GB |
| Text encoder Qwen3-VL-8B, uncensored fine-tune (Q4_K_M GGUF) | [`HauhauCS/Qwen3VL-8B-Uncensored-HauhauCS-Aggressive`](https://huggingface.co/HauhauCS/Qwen3VL-8B-Uncensored-HauhauCS-Aggressive) | 5.0 GB |
| Vision projector mmproj (F16, editing) | [`HauhauCS/Qwen3VL-8B-Uncensored-HauhauCS-Aggressive`](https://huggingface.co/HauhauCS/Qwen3VL-8B-Uncensored-HauhauCS-Aggressive) | 1.2 GB |
| VAE (bf16) | `Comfy-Org/Qwen-Image-2.1` | ~0.4 GB |
| **Total** | | **~13.3 GB resident per model, ~20 GB on disk** |

The full stack — diffusion + text encoder + mmproj + VAE — fits in the 16 GB VRAM: ~13.3 GB resident for both the 40-step base (`Q6_K_XL`) and the Turbo (`Q6_K_XL`). sd.cpp's auto-fit keeps the diffusion weights in VRAM first and moves the text encoder to RAM only when a larger quant, 2048² or many edit references need the space, so no offload flags are set. Image editing with reference images is enabled by default (`--llm_vision`). The bundled gateway entries are the 8-step Turbo and the 40-step base (both official weights); `DOWNLOAD_TURBO=0` / `DOWNLOAD_BASE=0` skip either. For the base model the sd.cpp guide's quality reference is `--cfg-scale 6.0`; `1.0` skips the guidance pass — roughly 2× faster per step, at the cost of prompt adherence and small-text rendering. Its near-lossless alternative in official weights, the INT8 convrot safetensors (6.8 GB, `DOWNLOAD_INT8=1`), runs natively in sd.cpp but not faster than GGUF at 1024² (upstream benchmark in stable-diffusion.cpp PR #1857).

Speed flags in both bundled entries:

- `--sage-attn` — SageAttention2++ (INT8 Q/K, FP8 P·V) in the diffusion transformer; needs the installer's native sm_120 build with CUDA ≥ 12.8. `--fa` keeps flash attention for the text encoder and for attention Sage cannot run. Sage quantizes attention, so compare text rendering against a run without it.
- `--model-args qwen_image_2_1_prefix_cache_type=f16` — the prefix KV cache computes text and reference-image tokens once per run (upstream: ~15% faster text-to-image, ~1.9× faster edits). With Sage on it would default to FP32 (4 GiB per 1024² reference); f16 halves that.

Other GGUF quants: `DIFFUSION_QUANT`/`TURBO_QUANT` pick the base/Turbo quant — `Q8_0` (7.6 GB — auto-fit then moves the text encoder to RAM) or the Q4 sizes for more headroom. `DIFFUSION_REPO=leejet/Qwen-Image-2.1-GGUF` (Q4_0/Q6_K/Q8_0, underscore naming) provides alternative GGUF quants of the official base weights. The prompt processor swaps via `TE_REPO`/`TE_QUANT` — the mmproj follows the TE repo (`MMPROJ_REPO` overrides): the bundled HauhauCS uncensored fine-tune is a same-size drop-in for the official `Qwen/Qwen3-VL-8B-Instruct-GGUF` encoder, and `TE_REPO=unsloth/Qwen3-VL-8B-Instruct-GGUF TE_QUANT=UD-Q5_K_XL` (5.9 GB dynamic quant) is the fidelity bump at ~14.1 GB resident. A/B against `TE_REPO=Qwen/Qwen3-VL-8B-Instruct-GGUF` if prompt adherence drifts — the TE is a fine-tune of the weights the official DiTs were trained against.

### Install & use

```bash
sudo ./scripts/server/install-qwen-image-sdcpp.sh   # binary + ~20 GB of models into /opt/sdcpp (official base + Turbo)
```

Then add the `qwen-image-2.1` and `qwen-image-2.1-turbo` entries to the gateway config (see [`config/gem12gpu.yaml`](config/gem12gpu.yaml)) and restart the gateway. `DOWNLOAD_BASE=0` / `DOWNLOAD_TURBO=0` skip either model's weights.

The script pins an sd.cpp release (`SDCPP_RELEASE`, or `latest` to track master). No Linux CUDA binaries are published, so it builds that tag from source; re-running it after the pin changes rebuilds sd-server, otherwise the existing binary is kept.

### Turbo: 8-step Qwen-Image-2.1 ([`unsloth/Qwen-Image-2.1-Turbo-GGUF`](https://huggingface.co/unsloth/Qwen-Image-2.1-Turbo-GGUF))

`qwen-image-2.1-turbo` is a distilled checkpoint of the official 7B DiT: **8 steps at CFG 1.0** with the model card's sigma schedule instead of 40 steps, so a 1024² image takes roughly a fifth of the time. It shares the text encoder, mmproj and VAE with the base model — only the diffusion file differs. The bundled entry uses **Q6_K_XL** (6.7 GB, LPIPS 0.050 against the bf16 Turbo; the card's recommended Q4_K_M is 4.2 GB at 0.153, Q8_0 is 7.6 GB at 0.036): ~13.3 GB resident.

- Steps, CFG, sampler and sigmas come from the gateway command line. sd-server's OpenAI endpoints (`/v1/images/generations`, `/v1/images/edits`) only take `prompt`, `size` and `n` from the request, so Open WebUI and API clients cannot push Turbo off its schedule. In sd-server's own web UI keep steps at 8 and CFG at 1.0 — 20–40 steps or CFG > 1 degrade a distilled model.
- Turbo is good enough for everyday generation and edits; the 40-step base is the quality reference (higher `--cfg-scale` for prompt adherence). The two share the single VRAM slot like any model pair — switching reloads sd-server. ComfyUI adds official-weights NVFP4 base workflows.
- Many edit references or 2048² need more VRAM; auto-fit then moves the text encoder to RAM. `DIFFUSION_QUANT=Q4_K_M TURBO_QUANT=Q4_K_M` frees ~2.5 GB for those cases.
- Licence: Qwen Research License, non-commercial, like the base model.

> The browser UI is compiled **into** the sd-server binary (`SD_SERVER_BUILD_FRONTEND=ON`, needs Node ≥ 20 + pnpm ≥ 10, installed automatically). If you ever see a plain *"Stable Diffusion Server is running"* text instead of the UI, the binary was built without the frontend — re-run the installer and it will rebuild with it.

- **Browser**: open `http://<gem12>:1234/` — the landing page lists web apps and API models; click **qwen-image-2.1-turbo**. The gateway starts sd-server (first load takes a few seconds) and proxies its embedded web UI, including websockets.
- **API**: `POST /v1/images/generations` with `{"model": "qwen-image-2.1-turbo", "prompt": "..."}` — same on-demand loading as chat models.
- **Image editing**: enabled by default — the config ships with `--llm_vision` (mmproj), so reference images work out of the box, in the UI or via the API.
  - The output canvas of an edit is the **first reference image's own size** unless the request carries `size` (sd-server overrides `--width/--height` for edits) — read from the sd.cpp source, not measured. Large photos therefore render large (VRAM and time grow with the canvas; auto-fit moves the text encoder to RAM first); pass `size` (e.g. `1024x1536`) from API clients to choose the canvas. Open WebUI and the gateway's image-as-model chat path send no edit size (Open WebUI only with `IMAGE_EDIT_SIZE` set — a fixed square distorts portrait photos). ComfyUI scales references to the encoder's `resolution` itself.
  - `/v1/images/edits` also accepts an OpenAI `mask` upload, parsed by sd-server; whether it confines a Qwen-Image edit has not been verified here — for guaranteed 1:1 outside a region use the ComfyUI masked workflows.

> **Note:** Make sure the sd-server port differs from the gateway port (`--listen-port 1235` vs gateway `1234` in the bundled configs) — the loop protection applies to image backends too.

### ComfyUI for advanced workflows (composition, masked 1:1 edits)

[`scripts/server/install-comfyui.sh`](scripts/server/install-comfyui.sh) installs ComfyUI as another gateway-managed web app (`comfyui`, port 8188, bound to loopback — no extra firewall rules). It reuses the Qwen-Image-2.1 models already downloaded for sd-server via symlinks, and downloads the **[NVFP4 package](https://huggingface.co/BennyDaBall/Qwen-Image-2.1-NVFP4)** — attention/MLP matrices in native Blackwell FP4 (sensitive layers BF16), loaded by core ComfyUI nodes and noticeably faster than GGUF on the RTX 5060 Ti. Four ready-made workflows (Text-to-Image, Image Editing, Transparent RGBA, 2K Typography) come preloaded in the UI's Workflows panel. Turbo (8 steps) uses the **[BennyDaBall Turbo NVFP4](https://huggingface.co/BennyDaBall/Qwen-Image-2.1-Turbo-NVFP4)** transformer (5.7 GB, sensitive layers kept BF16) with the base NVFP4 encoder — 13.9 GB with the VAE, fully VRAM-resident (the package's own 9.3 GB encoder would not fit beside it); `DOWNLOAD_TURBO=0` skips it. Its six `Turbo_*` workflows (Text-to-Image, Image Editing, Transparent RGBA, Multiple References, Typography, 2K Typography) are installed with the encoder name rewritten — all on the official 8-step ManualSigmas schedule at CFG 1. The gateway starts/kills ComfyUI exactly like sd-server, so the single VRAM slot stays automatic.

```bash
sudo ./scripts/server/install-comfyui.sh   # after install-qwen-image-sdcpp.sh
```

Plain editing (the upstream `02_Image_Editing` / `Turbo_02_Image_Editing`) re-renders the whole picture from the reference: faces and untouched areas drift slightly, and there is no mask input. For photo work that must keep people or places as they are, the repo ships its own workflows in [`config/comfyui-workflows/`](config/comfyui-workflows) (copied to the Workflows panel on every installer run, `Turbo_` variants for the 8-step model):

| Workflow | Use |
| --- | --- |
| `Edit_01_Masked` | Right-click the loaded image → *Open in MaskEditor*, paint the area that may change, Save. The prompt describes the change; the result is pasted into the **original** through the feathered mask, so everything outside it is the original's pixels at the original resolution. |
| `Edit_02_Keep_Subject_New_Scene` | Paint the people to keep; the prompt describes the new place. The painted people are pasted back from the original, everything else comes from the edit. |
| `Edit_03_Multi_Reference` | Several references (`<image1>`, `<image2>`, …, up to 16 inputs, the model takes up to 10) — the 40-step base counterpart of `Turbo_04_Multiple_References`. |

The installer overwrites these files on every run (`scripts/server/update.sh` included) — save customised copies under another name.

How the masked workflows work and where they stop:

- The edit runs on the reference downsized to about 1 MP (the encoder's `resolution` widget; the output takes the aspect ratio of the first image), is scaled back to the original's exact size, then composited. Large photos therefore get a soft edit inside a sharp original: the regenerated area has at most ~1 MP of detail.
- *Grow* (mask spread in px) and the *blur radius* (seam softness) are the two knobs; the seam is blended over roughly the blur radius, so the painted subject is exact except for its outermost rim. With nothing painted, `Edit_01` returns the original and `Edit_02` returns the plain edit.
- The model does not see the mask: the prompt must say what changes and what stays. Changing a pose or position comes from the prompt and the references only — the pasted subject keeps its original pose, so repositioning means regenerating it (use `Edit_03` or the plain editing workflow).
- The pasted-back subject keeps its original lighting; ask for a matching light direction in the prompt.

Composition without masks = the Editing workflow with several reference images. GGUF remains available as the fallback loader ( leejet/ComfyUI-GGUF node + the symlinked sd-server GGUF files).

### Caveats

- One backend at a time: opening the image app kills the loaded chat model, and a coding-agent request kills the image app — even mid-generation (`drain_timeout` bounds the wait for in-flight requests; browser websockets do not block switches).
- If the tab sits idle past `auto_unload`, sd-server is unloaded and the app needs a refresh (an open websocket counts as activity, so a live tab keeps it loaded).
- ComfyUI is a drop-in alternative for graph workflows: install it with [`scripts/server/install-comfyui.sh`](scripts/server/install-comfyui.sh) (uses the leejet/ComfyUI-GGUF node plus the same GGUF/encoder/VAE files).
- Qwen-Image-2.1 weights are released under the Qwen Research License — non-commercial use only.

## ChatGPT-style UI: Open WebUI (chat + image generation)

[`scripts/server/install-open-webui.sh`](scripts/server/install-open-webui.sh) installs [Open WebUI](https://docs.openwebui.com) as its own always-on systemd service (port 8080, uv-managed venv at `/opt/open-webui`, chats/accounts persisted in `/opt/open-webui/data`). The gateway knows nothing about it — Open WebUI is a pure API client of the gateway:

- **Chat**: the model picker lists every gateway model (`qwen-4-35b-a3b`, `qwen-image-2.1-turbo`, …); picking one loads it on demand exactly like opencode does, with streaming and full conversation history. New chats preselect `qwen-4-35b-a3b` (`DEFAULT_MODEL=` overrides it at install).
- **Images (toggle)**: in a chat, enable the image toggle in the composer (or use `/image <prompt>`) with a regular chat model selected. The image is generated through the gateway's `/v1/images/generations` with `qwen-image-2.1-turbo` (8 steps, 1024×1024) — model, size and endpoint are preconfigured via environment variables; switch to another sd-server model in *Admin Settings → Images* (width/height in multiples of 32, e.g. 2048×2048). Request timeouts are also preconfigured (no total limit, no stream idle cap), so a model still loading never kills a pending chat or image request.
- **Images (as a model)**: the image models are in the model picker too (`qwen-image-2.1`, `qwen-image-2.1-turbo`). Pick one, describe the image in the message, and the reply is the image; attach a picture and the message becomes an edit. See [Image models in chat](#image-models-in-chat-image_chat) for what to know before using it.
- **Editing** (reference images) works in Open WebUI too: Image Edit is enabled with the same gateway and model, so uploading an image and asking for a change goes through `/v1/images/edits` (multipart; the gateway reads the `model` form field and forwards the upload untouched). sd-server's own UI at `http://<host>:1234/app/qwen-image-2.1-turbo` remains available for multi-image composition.
- **Persistent settings**: Open WebUI stores these in its database after the first start, so the installer's values only seed a fresh install; existing installs keep theirs until changed in the admin panel. Steps, CFG and sampler always come from the gateway command line, never from Open WebUI.

```bash
sudo ./scripts/server/install-open-webui.sh          # OPEN_WEBUI_PORT=8081 to override the port
```

Open `http://<host>:8080`; the first account created becomes admin. Mixed chat-and-image conversations work, but remember there is still one backend slot: each switch between a chat model and sd-server reloads a model (~10–30 s). The same caveat applies as with any client — an incoming image request kills a loaded chat model mid-stream only after `drain_timeout`.

Manage with `systemctl {status|restart|stop} open-webui`, logs via `journalctl -u open-webui -f`; re-run the installer to upgrade.

### Image models in chat (`image_chat`)

A `kind: web` model with `image_chat: true` (both bundled sd-server entries) is listed in `/v1/models` and accepted by `/v1/chat/completions`. The gateway reads only the **last user message**: its text becomes the prompt for `/v1/images/generations`, or — when the message carries images as `data:` URLs — for `/v1/images/edits` with those images as references. The reply is one assistant message whose content is the image as a markdown data URL (`![Generated image](data:image/png;base64,…)`), streamed as SSE when the client asks for a stream (with keep-alive comments while the image renders). Steps, CFG and sampler come from the model's command line, like every other image path; `/v1/completions`, `/v1/messages` and `/v1/responses` stay closed to web models.

Things worth knowing:

- **Background tasks are answered without rendering.** Open WebUI sends title, tag and follow-up prompts to the selected model. Prompts starting with `### Task:` (Open WebUI's template marker) get a small JSON stub (`{"title": "Image", ...}`) instead of a generation, so a chat with an image model is titled "Image" and costs no GPU time. A customised task template that drops the marker would trigger a render per task — set a chat model as the task model then.
- **Keep image chats separate.** The image lives inline in the conversation, so continuing the same chat with a *text* model sends the base64 along as tokens and overflows its context. Start a new chat for text. Chat UIs also resend the whole history on every message: after roughly twenty generated images the request exceeds `max_body_size` (64MB) and the gateway answers 413.
- **One slot.** Rendering holds the same single generation slot as chat requests; opening an image model kills the loaded chat model and the next chat message reloads it (see Caveats).
- **Only data-URL images** are used as edit references; remote image URLs are ignored.

#### Using Makefile (recommended)

```bash
git clone <repo-url>
cd llm-gateway
cp config/example.yaml config.yaml
make build
./llm-gateway
```

#### Using Go directly

```bash
git clone <repo-url>
cd llm-gateway
cp config/example.yaml config.yaml
go build -o llm-gateway ./cmd/gateway
./llm-gateway
```

### Using Docker

The gateway runs in a Go Alpine container. Your `config.yaml` is mounted into the container so you can edit it on the host.

```bash
git clone <repo-url>
cd llm-gateway
cp config/example.yaml config.yaml
make docker
```

The gateway will be available at `http://localhost:1234`.

## Updating backends and apps

The installers pin upstream versions (sd.cpp release, ComfyUI release + GGUF node commit, open-webui) so a re-run reproduces a known-good install; llama.cpp always builds `master`. [`scripts/server/update.sh`](scripts/server/update.sh) re-runs the installers in `latest` mode — everything installed, or the components named:

```bash
./scripts/server/update.sh                  # llama, basalt, sdcpp, comfyui, openwebui — whatever is installed
./scripts/server/update.sh basalt sdcpp     # only these
```

| Component | Latest means | Pin variable |
|---|---|---|
| `llama` | `master`, rebuilt for the hardware chosen at install (`~/.config/llm-gateway/llama-hw-choice`, or `HW_CHOICE=`) | — |
| `basalt` | newest Basalt release tarball (`uv sync` + regenerating `~/.config/llm-gateway/basalt-qwen-4-35b-a3b.json`, no sudo) | `BASALT_RELEASE`, `BASALT_CONTEXT` |
| `sdcpp` | newest stable-diffusion.cpp release tag; rebuilds only when it changed, skips model downloads (`SKIP_MODELS=1`) | `SDCPP_RELEASE` |
| `comfyui` | newest ComfyUI release + ComfyUI-GGUF default branch | `COMFY_REF`, `GGUF_NODE_REF` |
| `openwebui` | newest open-webui on PyPI; the service is restarted | `OPEN_WEBUI_VERSION` |

Run it as your normal user; it uses sudo where needed. Running backends are stopped and the gateway starts the new version on the next request; model files are kept. The same variables set to `latest` work with a single installer, e.g. `sudo env COMFY_REF=latest ./scripts/server/install-comfyui.sh`. If an update breaks something, re-run that installer without the variable to return to the pinned version — except Open WebUI, whose database migrations only go forward: back up `/opt/open-webui/data` before updating it.

## Cleaning up old downloads

Model swaps leave old files behind. [`scripts/server/cleanup.sh`](scripts/server/cleanup.sh) lists what nothing references any more, with sizes, and deletes it with `--apply`:

```bash
sudo ./scripts/server/cleanup.sh            # dry run
sudo ./scripts/server/cleanup.sh --apply    # delete
```

- Image models in `/opt/sdcpp/models` and ComfyUI's `diffusion_models`, `text_encoders`, `vae` whose file name is in neither the gateway config (`/etc/llm-gateway/config.yaml`, comment lines ignored; `--config` overrides) nor a saved ComfyUI workflow. Models used only in unsaved ComfyUI graphs look unused — save the workflow first.
- Basalt `.basalt` packs in `~/basalt/models` whose filename is not referenced by the gateway config or `~/.config/llm-gateway/basalt-*.json`.
- EXL3 model directories in `/opt/exllamav3/models` whose name the config doesn't contain (e.g. a previous quant after a bump).
- Interrupted downloads (`*.part`, Hugging Face `*.incomplete`) and dangling ComfyUI model symlinks.
- llama.cpp `-hf` downloads of GGUF repos no `-hf` / `--spec-draft-hf` in the config names, in the gateway user's HF hub cache and legacy `~/.cache/llama.cpp` — including the shared `hub/blobs/xx/<sha>` files newer `huggingface_hub` versions keep outside the repo folder, once no kept repo links to them. Non-GGUF repos (e.g. Open WebUI's embedding models) are left alone.

Optional extras, each re-created on demand:

| Flag | Clears |
|---|---|
| `--caches` | uv package caches (root's and the gateway user's), Hugging Face Xet chunk caches, `~/.cache/ccache`, `~/.cache/vllm` |
| `--build` | `~/llama_build` — the llama.cpp checkout; `install-llama.sh` re-clones it on every run and `llama-server` does not use it |
| `--backends` | `/opt/vllm` (with its `/usr/local/bin/vllm` wrapper and `python3-vllm` link) and `/opt/exllamav3` when no config entry runs them |

```bash
sudo ./scripts/server/cleanup.sh --caches --build --backends            # dry run
sudo ./scripts/server/cleanup.sh --caches --build --backends --apply    # delete
```

Run it after syncing `/etc/llm-gateway/config.yaml` with a newly installed model; until the config names it, the model counts as unused.

## Build & Run

```bash
make build
./llm-gateway
```

## Testing & Linting

```bash
make test     # Run vet, lint, and tests
make all      # Run vet, lint, tests, and build
make tools    # Install dev tools (golangci-lint)
```

## Graceful Shutdown

Sending `SIGINT` or `SIGTERM` will trigger a graceful shutdown: the active model process is terminated, and the gateway stops accepting new connections.

## Autostart with systemd

The gateway includes built-in `--install` and `--uninstall` commands that set up a systemd service, install the binary to `/usr/local/bin`, and prompt which config to place at `/etc/llm-gateway/config.yaml`.

The service is configured to run as the user who invoked `sudo` (detected via `$SUDO_USER`). This ensures the backend process (e.g., `llama-server`) can find tools installed in `~/.local/bin` and writes model cache to the correct `~/.cache/huggingface` directory.

> **Note:** If your home directory is encrypted (e.g. ecryptfs or an unlocked-at-login LUKS volume), the model cache won't be accessible at boot before you log in. In that case, set `HF_HOME` to an unencrypted path in the backend `command`, for example prepend `HF_HOME=/var/cache/huggingface llama-server …`.

### Install

Run from the directory where the zip was extracted (the binary and `config/` directory must be in the same location):

```bash
sudo ./llm-gateway --install
```

The installer will prompt for:

1. **Config** — pick one of the bundled `config/*.yaml` files (or keep an existing one).
2. **Service type** — choose the systemd unit that matches your GPU setup:
   - `[1] Generic / Vulkan` — iGPU only (Radeon 780M, Intel iGPU). No NVIDIA ordering.
   - `[2] CUDA / eGPU` — NVIDIA GPU (RTX 5060 Ti eGPU via OCuLink/Thunderbolt, or any NVIDIA dGPU). Starts after `nvidia-persistenced.service`, loads `nvidia-uvm`, creates the `/dev/nvidia-uvm` device nodes if missing (devtmpfs does not create them, and under `NoNewPrivileges` the gateway cannot use the setuid `nvidia-modprobe` helper that normally does — a missing node makes cuInit fail with "unknown error" and the backend silently falls back to CPU), then runs a full `nvidia-smi` query before `llm-gateway` starts. This matches the manual recovery sequence that warms the GPU on cold boot. If NVIDIA is not ready yet, the unit fails and systemd retries instead of starting the gateway in a CPU-fallback state.

### Remove

```bash
sudo ./llm-gateway --uninstall
```

### Manage the service

```bash
# Start / stop / restart
sudo systemctl start/stop/restart llm-gateway

# Check status
sudo systemctl status llm-gateway

# View logs
sudo journalctl -u llm-gateway -f
```

The service has `Restart=on-failure` with a 10-second delay, so it will automatically recover from crashes.
