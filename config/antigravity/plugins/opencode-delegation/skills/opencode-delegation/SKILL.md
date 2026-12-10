---
name: opencode-delegation
description: Delegates read-only codebase scouting/exploration (opencode_scout) and bounded implementation, refactoring, boilerplate, or test-fix loops (opencode_execute) to a configured OpenCode worker via the local-opencode MCP server. Use for multi-file exploration (4+ files), edits over ~50 lines, or multi-iteration build/test loops; do not use for micro-edits under ~30 lines or parallel subtasks.
---

# OpenCode Delegation Workflow

Use the `local-opencode` MCP server (`opencode_scout`, `opencode_execute`, `opencode_reset_session`, `opencode_session_status`) to offload multi-file exploration and bounded mechanical implementation while keeping architecture, risk assessment, and final diff review in the orchestrator.

## Role Selection (Route by Risk & Scope)

- **Scout / Explorer (`opencode_scout`) — Read-Only**:
  - Multi-file codebase searches, tracing call flows across 4+ files, or summarizing unfamiliar modules (`mode: "explore"`).
  - Read-only architecture analysis, risk spotting, or diff review (`mode: "plan"`).
  - Runs ephemerally by default so it never pollutes the implementer's session.
- **Implementer (`opencode_execute`) — Write + Test**:
  - Well-specified implementation or refactoring exceeding ~50–80 lines of code.
  - Pattern-driven or repetitive code (handlers, DTOs, schemas, migrations, UI components, unit/integration tests, mocks).
  - Tasks expected to require 2+ `edit -> build/lint/test -> fix` cycles or bulk renaming across many files.
- **Keep Native (Orchestrator)**:
  - Micro-edits under ~30–50 lines or 1–2 quick targeted file lookups where writing a brief costs more than acting directly.
  - Architecture decisions, ambiguous specs, or high-risk changes (concurrency, transactions, auth/security, migrations).
  - Final `git diff` review or genuinely parallel subtasks when using a single-slot backend.

## Hard Operational Rules

1. **Strictly sequential execution**: Local/single-slot backends hold **one active KV slot**. **NEVER** emit multiple `opencode_execute` or `opencode_scout` calls in parallel (or mix them concurrently). Wait for the previous call to finish and inspect its output before issuing the next call.
2. **Self-contained, verifiable briefs**:
   - Explicitly instruct the delegated agent **not to spawn subagents** when running on a single-slot backend.
   - Include exact target file paths, reference files/patterns to follow, concrete interfaces/signatures, and behavioral constraints.
   - For `opencode_execute`, specify exact local verification commands (e.g., `go test ./...`, `make test`, `npm run typecheck`, `pytest`) and instruct it to fix failures before returning.
3. **Session & KV-cache hygiene**:
   - Do codebase scouting (`opencode_scout`) **before** starting an implementation streak so you don't evict the implementer's warm KV cache on a single-slot server.
   - Keep `reset_session: false` (default) across sequential steps of the **same feature** in `opencode_execute`.
   - Call `opencode_reset_session` (or pass `reset_session: true`) when switching to an unrelated feature, after a major rebase/branch switch, or once `turn_count` reaches ~10–12 turns.
4. **Offline fallback (`BACKEND_UNREACHABLE`)**: If `opencode_scout` or `opencode_execute` returns `BACKEND_UNREACHABLE`, immediately fall back to native Antigravity tools for the rest of the task/session without retrying `local-opencode`.
5. **Two-strike escalation**: If the delegated executor fails on the same bug or test failure twice, stop delegating that sub-problem and resolve it directly yourself.
6. **Mandatory verification**: After `opencode_execute` returns, check the reported `Tools:` summary, inspect `git diff` (for non-trivial changes), and confirm verification passed before reporting completion to the user.
