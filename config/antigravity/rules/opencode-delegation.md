---
trigger: always_on
---

# OpenCode Delegation Routing

For multi-file codebase scouting/exploration (4+ files), bounded implementation over ~50 lines, boilerplate/tests, or multi-step `edit -> test -> fix` loops, load and follow the `opencode-delegation` skill and delegate via the `local-opencode` MCP server (`opencode_scout` for read-only exploration, `opencode_execute` for implementation). Never invoke `opencode_scout` or `opencode_execute` in parallel.
