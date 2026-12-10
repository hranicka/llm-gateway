# OpenCode Delegation Routing

For multi-file codebase scouting/exploration (4+ files), bounded implementation over ~50 lines, boilerplate/tests, or multi-step `edit -> test -> fix` loops, load and follow the `opencode-delegation` skill and delegate via the `local-opencode` MCP server (`opencode_scout` for read-only exploration, `opencode_execute` for implementation).

- **Strictly sequential**: Never invoke `opencode_scout` or `opencode_execute` in parallel.
- **Offline fallback**: If any `local-opencode` tool returns `BACKEND_UNREACHABLE`, stop delegating to `local-opencode` for the rest of the task/session and fall back immediately to native Antigravity tools without retrying.
