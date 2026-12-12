---
name: opencode-delegation
description: Delegates read-only codebase scouting/exploration (opencode_scout, preferred over built-in research for multi-file surveys) and simpler, well-specified coding or test-fix loops (opencode_execute, only with comprehensive detailed instructions) to a configured OpenCode worker via the local-opencode MCP server.
---

# OpenCode Delegation Workflow

Use the `local-opencode` MCP server (`opencode_scout`, `opencode_execute`, `opencode_reset_session`, `opencode_session_status`) to offload multi-file scouting/exploration and well-specified mechanical implementation while keeping architecture, risk assessment, and final diff review in the orchestrator.

## Role Selection (Route by Risk & Scope)

- **Scout / Explorer (`opencode_scout`) — Read-Only (Preferred over built-in `research`)**:
  - Prefer `opencode_scout` over Antigravity's built-in `research` subagent for multi-file codebase searches, tracing call flows across 3+ files, or surveying unfamiliar modules (`mode: "explore"`).
  - Read-only architecture analysis, risk spotting, or diff review (`mode: "plan"`).
  - Runs ephemerally by default so it never pollutes the implementer's session.
- **Implementer (`opencode_execute`) — Write + Test (Comprehensive Brief Required)**:
  - Delegate simpler, well-specified implementation or refactoring exceeding ~50–80 lines of code.
  - Pattern-driven or repetitive code (handlers, DTOs, schemas, migrations, UI components, unit/integration tests, mocks).
  - Tasks expected to require 2+ `edit -> build/lint/test -> fix` cycles or bulk renaming across many files.
  - **Gate**: Only delegate to `opencode_execute` when the design is settled and you can write **comprehensive, detailed, self-contained instructions**. If requirements are still ambiguous, keep it native until the spec is concrete.
- **Keep Native (Orchestrator)**:
  - Micro-edits under ~30–50 lines or 1–2 quick targeted file lookups where writing a brief costs more than acting directly.
  - Open-ended architecture/design decisions, ambiguous specs, or high-risk changes (concurrency, transactions, auth/security, migrations).
  - Final `git diff` review or genuinely parallel subtasks when using a single-slot backend.

## Implementer Brief Checklist (`opencode_execute`)

Every `opencode_execute` prompt must be comprehensive and self-contained so a smaller local model can execute in one pass without guessing:

1. **Exact file paths**: Files to create/modify and reference files whose conventions/patterns to follow.
2. **Concrete interfaces & behavior**: Exact function/method/type signatures, inputs/outputs, error handling, edge cases, and explicit non-goals (what NOT to touch).
3. **Subagent constraint**: Explicitly instruct the delegate **not to spawn subagents** on a single-slot backend.
4. **Verification commands**: Exact local build/lint/test commands (e.g., `go test ./...`, `make test`, `npm run typecheck`, `pytest`) and instructions to fix any failures before returning.

## Hard Operational Rules

1. **Strictly sequential execution**: Local/single-slot backends hold **one active KV slot**. **NEVER** emit multiple `opencode_execute` or `opencode_scout` calls in parallel (or mix them concurrently). Wait for the previous call to finish and inspect its output before issuing the next call.
2. **Session & KV-cache hygiene**:
   - Do codebase scouting (`opencode_scout`) **before** starting an implementation streak so you don't evict the implementer's warm KV cache on a single-slot server.
   - Keep `reset_session: false` (default) across sequential steps of the **same feature** in `opencode_execute`.
   - Call `opencode_reset_session` (or pass `reset_session: true`) when switching to an unrelated feature, after a major rebase/branch switch, or once `turn_count` reaches ~10–12 turns.
3. **Offline fallback (`BACKEND_UNREACHABLE`)**: If `opencode_scout` or `opencode_execute` returns `BACKEND_UNREACHABLE`, immediately fall back to native Antigravity tools for the rest of the task/session without retrying `local-opencode`.
4. **Two-strike escalation**: If the delegated executor fails on the same bug or test failure twice, stop delegating that sub-problem and resolve it directly yourself.
5. **Mandatory verification**: After `opencode_execute` returns, check the reported `Tools:` summary, inspect `git diff` (for non-trivial changes), and confirm verification passed before reporting completion to the user.
