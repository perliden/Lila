# Effect Annotation & Diagnostic ID Shortening — 2026-12-28

Source prompt: `Prompts/EFFECT_ANNOTATION_SHORTENING.md`

## Summary

Implemented the hard cutover from `@sideEffects(...)` / `@forbidSideEffects(...)` to `@effects(...)` / `@banEffects(...)`, and renamed the three `@allow(...)` warning IDs:

- `missingSideEffects` -> `missingEffects`
- `broadSideEffects` -> `broadEffects`
- `redundantSideEffects` -> `redundantEffects`

No runtime, bytecode-instruction, LilaVM, or C-backend semantics changed.

## Changes

- **Parser/AST:** `AnnotationListParser` accepts `@effects` and `@banEffects`, stores `"effects"` / `"banEffects"` in `rawNames` for reflection, and emits targeted rename parse errors for the old spellings. `LilaWarningID` cases are renamed with unchanged bit masks; `parseAllowID` returns `.renamed(old, to:)` for the three old IDs. Added `LilaCompileError.Kind.allowRenamedWarning` and located parser diagnostic with exact token span. Updated `@pure`/`none` hint text to `@effects(...)`.
- **Reflection:** `ComptimeVMHost.makeEffectAnnotations` synthesizes `"effects"`; parser reflection raw names report `"effects"` / `"banEffects"`. Public reflection query APIs (`reflect.sideEffects`, etc.) are unchanged.
- **Diagnostics/strictness/type checking:** Updated all user-facing diagnostic text, bracketed tags (`[missingEffects]`, `[broadEffects]`, `[redundantEffects]`), pretty-printed types, raw-name allowlists (`Callable` bounds, closures, type headers), and diagnostic strings across type checker, pointer checker, typespec checker, parser, AST, and `LilaBench` embedded LILA snippet.
- **Caching:** Bumped `LilaCacheConfig.schemaVersion` from 9 to 10 because serialized AST/IR cache DTOs persist `rawNames`.
- **Stdlib/examples/tests/docs:** Renamed annotations and IDs across `LilaStandardLibrary/`, `Examples/`, `Tests/`, `README.md`, `docs/LANGUAGE_REFERENCE.md`, and all affected `docs/language/*.md` (including previously missed `BORROWING_AND_LIFETIMES`, `FORWARD_PIPE`, `POINTERS_AND_OWNERSHIP`, `SYNCHRONIZED_OBJECTS`, `WHERE_MODULES`). Updated the `SIDE_EFFECTS.md#8-adaptive-generic-side-effects-effectsbase-adapts` link anchor and stale `SideEffectSet` doc references to `LilaEffectSet`.
- **Tests added:**
  - `Tests/LilaSideEffectsTests.swift`: `testRenamedEffectAnnotationMigrationDiagnostics` verifies old attribute rename errors (message, line/column, span).
  - `Tests/LilaCheckedConversionsAndAllowTests.swift`: verifies all three old `@allow` IDs produce `allowRenamedWarning` with rename hint and exact ID `SourceSpan`.

## Findings / Notes

- Existing parser tests that asserted exact column numbers after annotations were updated for the shorter annotation lengths (`@effects` 4 chars shorter than `@sideEffects`; `@banEffects` 7 chars shorter than `@forbidSideEffects`).
- `docs/language/*.md` referenced an internal `SideEffectSet` type that does not exist in Swift; corrected the touched docs to `LilaEffectSet`.
- No medium/large code-health findings to log in `docs/CODE_HEALTH.md`.

## Verification

- `swift build --build-tests`: passed with 0 warnings.
- Full `swift test` (debug): 1086 tests, 0 failures.
