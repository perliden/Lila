# IR/VM Residual Debt Fixes

Fix the three remaining IR/VM debt entries from `docs/CODE_HEALTH.md` in an isolated worktree without editing `docs/CODE_HEALTH.md` or `docs/LANGUAGE_REFERENCE.md`:

1. Move special-layout classification and named field/variant role metadata into `IRLayoutTable`/layout structs so `VMTypeMetadata` and other VM runtime paths consume IR-owned numeric metadata rather than stdlib layout/field/variant names.
2. Remove `.any` from `IRType`/IR layout metadata and all verifier/lowering compatibility paths; migrate synthetic IR fixtures to exact IR types while preserving source-level descriptor compatibility.
3. Add a single IR-owned buffer-storage drop contract (`IRBufferLayout`/strategy) and a dedicated VM buffer drop action that traverses buffer storage once according to metadata, with scalar/no-drop buffers using a cheap no-op strategy.

Requirements:
- `swift build --build-tests` succeeds with 0 warnings; full debug `swift test` passes.
- Update `docs/language/IR_ABI.md`, tests, and add an implementation report.
- Use worktree `.opencode/tmp/` for scratch output; never `/tmp`.
