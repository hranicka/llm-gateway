---
description: Phased orchestrator on gem12 — Muse Glimmer 1.5 plans & reviews, Qwen 4 executes full implementation milestones (minimal GPU swaps)
---

Execute the user's task in **three coarse, strictly serial phases** so single-GPU `gem12` only swaps models twice:

Task: $@

1. **Plan & architect** — use `network-gem12/muse-glimmer-1.5-30b:high` (`planner` role) to design the full solution and write a complete, self-contained implementation spec (exact files, edge cases, and test commands).
2. **Implement milestone** — delegate the entire spec in one batch to `network-gem12/qwen-4-35b-a3b:high` (`worker` role). The worker implements everything, runs build/lint/tests, and returns a concise diff summary.
3. **Final review** — run one consolidated read-only review on `network-gem12/muse-glimmer-1.5-30b:high` (`reviewer` role) checking bugs, races, edge cases, and test coverage.

Never run subagents in parallel and never ping-pong per file between Glimmer and Qwen 4.
