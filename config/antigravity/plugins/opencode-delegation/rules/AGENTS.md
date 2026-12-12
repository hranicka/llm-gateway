# OpenCode Delegation Routing

Use the `opencode-delegation` skill and `local-opencode` MCP server (`opencode_scout`, `opencode_execute`, `opencode_reset_session`, `opencode_session_status`) to offload scouting and simpler well-specified implementation to OpenCode:

- **Scout / Explorer (`opencode_scout`)**: Prefer `opencode_scout` over Antigravity's built-in `research` subagent for read-only codebase scouting, multi-file searching/tracing (3+ files), unfamiliar module surveys, or read-only review (`mode: "explore"` or `"plan"`). Keep 1–2 quick targeted reads native.
- **Implementer (`opencode_execute`)**: Delegate simpler, well-specified coding tasks, boilerplate, unit/integration tests, mechanical refactors, and multi-step `edit -> build/lint/test -> fix` loops — **only when you provide comprehensive, detailed, self-contained instructions** (exact file paths, reference patterns, concrete signatures/types, edge cases, constraints, and exact verification commands).
- **Keep native**: Tiny micro-edits (<~30 lines), open-ended architecture/design decisions, ambiguous specs, or high-risk changes (auth/security, concurrency, transactions, migrations).
- **Strictly sequential**: Never invoke `opencode_scout` or `opencode_execute` in parallel.
- **Offline fallback**: If any `local-opencode` tool returns `BACKEND_UNREACHABLE`, stop delegating to `local-opencode` for the rest of the task/session and fall back immediately to native Antigravity tools without retrying.
