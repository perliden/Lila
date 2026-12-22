# Code Health Residual Debt Cleanup — 2026-12-22

User request: "Now fix all the remaining debt issues! And start parallel agents where possible."

Work was split across three isolated worktrees/sub-agents:
1. Replace the per-task value-keyed diagnostic span store with per-instance error spans.
2. Extend parser-recorded diagnostic spans to declaration headers and type-only occurrences.
3. Move IR special-layout/field-role metadata into IR, remove `.any` from `IRType`/IR metadata, and add a buffer-storage drop contract with dedicated VM traversal.
