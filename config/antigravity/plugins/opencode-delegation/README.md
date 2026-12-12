# OpenCode Delegation Plugin

Bundles the `local-opencode` stdio MCP server, the `opencode-delegation` skill, and an always-on routing rule into a single toggleable Antigravity plugin. When the plugin is enabled, Antigravity automatically spawns the stdio MCP server whenever Antigravity starts (no separate daemon or systemd service is needed).

## Exposed MCP Tools

- `opencode_scout`: Read-only codebase exploration (`mode: "explore"` or `"plan"`), ephemeral by default.
- `opencode_execute`: Bounded implementation, refactoring, and `edit -> build/lint/test -> fix` loops with persistent per-workspace sessions.
- `opencode_reset_session`: Clears cached `execute` / `scout` / `all` session IDs for a workspace.
- `opencode_session_status`: Reports lock state, configured models/agents, backend health, active sessions, and MCP-only usage summary.

## Configuration (`mcp_config.json` `env`)

- `OPENCODE_BIN`: Absolute path to the `opencode` binary.
- `OPENCODE_MODEL`: Default `provider/model` passed via `--model` (omit to use OpenCode's default).
- `OPENCODE_SCOUT_MODEL`: Optional dedicated `provider/model` override for `opencode_scout`.
- `OPENCODE_EXECUTE_AGENT`: Optional OpenCode agent for `opencode_execute` (default: `build`).
- `OPENCODE_SCOUT_AGENT`: Optional OpenCode agent for `opencode_scout` `mode: "explore"` (default: `explore`).
- `OPENCODE_HEALTH_URL`: Optional HTTP health endpoint checked before invoking OpenCode (e.g. `http://192.168.50.103:1234/health`). When unset, private/LAN `baseURL` providers in `opencode.json` still get a fast TCP reachability check.
- `OPENCODE_HEALTH_TIMEOUT_SEC`: Optional health check timeout in seconds (default: `1.5`).

## Usage Stats & Offline Fallback

Every `opencode_execute` and `opencode_scout` call logs a compact JSON record to `~/.cache/ag-opencode-mcp/usage.jsonl`. Inspect MCP-only usage anytime from the terminal:

```bash
python3 ~/.gemini/config/plugins/opencode-delegation/mcp/server.py --stats --days 7
python3 ~/.gemini/config/plugins/opencode-delegation/mcp/server.py --stats --all --json
```

When a configured local/LAN backend is offline, calls return `BACKEND_UNREACHABLE` within ~1.5s so Antigravity immediately falls back to its native tools.
