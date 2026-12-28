# LILA Effect Annotation & Diagnostic ID Shortening (`@effects` / `@banEffects`)

Status: Implementation-ready specification (surface-syntax and diagnostic rename, hard cutover)
Backend / Runtime Impact: No semantic, bytecode-instruction, LilaVM, or C runtime changes. Compile-time diagnostics, reflection annotation names, and serialized compiler-cache contents change.

## Goal

Shorten LILA's effect annotations and matching `@allow(...)` diagnostic IDs to concise, full-word names while keeping the compiler diff small and strictly mechanical.

## 1. Renames (Hard Cutover)

### Surface Attributes

| Old Syntax | New Syntax |
|---|---|
| `@sideEffects(...)` | `@effects(...)` |
| `@forbidSideEffects(...)` | `@banEffects(...)` |

### User-Facing Diagnostic & `@allow(...)` IDs

| Old ID | New ID |
|---|---|
| `missingSideEffects` | `missingEffects` |
| `broadSideEffects` | `broadEffects` |
| `redundantSideEffects` | `redundantEffects` |

`methodExceedsObjectEffects` already uses `Effects` and needs no change.

### Reflection (`reflect.annotations` / `reflect.hasAnnotation`)

- `reflect.annotations(target)` and `reflect.hasAnnotation(target, name)` report `"effects"` (replacing `"sideEffects"`) and `"banEffects"` (replacing `"forbidSideEffects"`).
- Synthetic annotations created for function/invocation types by `ComptimeVMHost` (`makeEffectAnnotations`) also use `"effects"`.

### Explicitly Out of Scope (Kept Untouched)

- Reflection effect-query APIs and union: `ReflectSideEffect`, `reflect.sideEffects`, `reflect.deinitSideEffects`, `reflect.getFuncSideEffects`, `reflect.getObjSideEffects`, `reflect.callerSideEffects`, `reflect.hasSideEffect`, `reflect.callerPermitsSideEffect` (and `reflect.isPure`).
- Internal Swift types, fields, and doc filenames: `LilaEffectSet` (the actual internal type; older docs say `SideEffectSet`), `LilaAnnotations` property names (`sideEffects`, `rawSideEffectTokens`, `forbiddenSideEffectTokens`, `allowedWarnings`), `LilaWarningID` bit masks, `docs/language/SIDE_EFFECTS.md`, etc.
- Historical archives under `Prompts/` and `Reports/`.

## 2. Targeted Migration Diagnostics

Matching LILA's State -> Globals hard cutover:

- Old attributes in parser (`LexiconAndPrimitives.swift`, `AnnotationListParser`):
  - `@sideEffects(...)` -> parse error: `'@sideEffects' was renamed to '@effects'`
  - `@forbidSideEffects(...)` -> parse error: `'@forbidSideEffects' was renamed to '@banEffects'`
  - Existing `@pure` and `none` hints now point to `@effects(...)`.
- Old IDs in `@allow(...)`:
  - `@allow(missingSideEffects)` / `@allow(broadSideEffects)` / `@allow(redundantSideEffects)` -> located compile error (`LilaCompileError.Kind.allowRenamedWarning(id:to:)`) with rename hint, e.g. `'broadSideEffects' was renamed to 'broadEffects'; use '@allow(broadEffects)'`, preserving the ID token `SourceSpan`.
  - Implemented via `LilaWarningID.parseAllowID` returning `.renamed(old, to: new)` and `LilaWarningID` cases renamed to `missingEffects`, `broadEffects`, `redundantEffects` (bit masks unchanged).

## 3. Compiler, Stdlib, Tests & Docs Checklist

### Parser & AST

- Sources: `Sources/LilaCompiler/LilaParser/`, `Sources/LilaCompiler/LilaAST/`.
- Accept `@effects(...)` and `@banEffects(...)` in every position previously accepting `@sideEffects(...)` and `@forbidSideEffects(...)` (declarations, type headers, typespec requirements, function types, `Invocation<R>`, `Callable(...)` bounds, closures).
- Emit targeted rename errors for `@sideEffects` and `@forbidSideEffects`.
- Update `LilaWarningID` parsing/cases and `parseAllowArguments` for the three new IDs and rename hints.
- Update raw-name allowlists used to validate annotation names:
  - `LilaParser/TypespecAndGenericParsers.swift`
  - `LilaTypeChecker/ScopeResolution.swift`
  - `LilaTypeChecker/ClosuresAndWhere.swift`
- Pretty-print `@effects(...)` / `@banEffects(...)` in `LilaAST/ASTDeclarations.swift` and `LilaType.formatEffectPrefix` in `ASTTypesAndEffects.swift`.

### Diagnostics, Strictness & Comptime Reflection

- Files include `LilaTypeChecker/`, `LilaStrictnessChecker.swift`, `LilaVMComptimeEvaluator.swift` (`ComptimeVMHost`), `LilaPointerChecker/`, `LilaTypespecChecker/`, `LilaParser/` diagnostic strings, and `Sources/LilaBench/LilaBench.swift` embedded LILA snippet.
- Update all bracketed diagnostic tags to `[missingEffects]`, `[broadEffects]`, `[redundantEffects]` (including `LilaCompileError.Kind.strictnessMissingSideEffects` rendered text; internal Swift case/helper names may remain).
- Update all diagnostic messages, strictness suggestions, and pretty-printed types to spell `@effects(...)` and `@banEffects(...)`.
- Update `reflect.annotations` / `reflect.hasAnnotation` strings to `"effects"` / `"banEffects"`.
- Keep `reflect.sideEffects` etc. unchanged.
- **Cache version:** raw annotation names (`rawNames`) are serialized in AST cache DTOs (`LilaCacheDTOs/ASTExprStmtAndTypeDTOs.swift`) and IR cache DTOs (`LilaCacheDTOs/CoreAndIRPrimitivesDTOs.swift`), so bump `LilaCacheConfig.schemaVersion` in `LilaCompilationCache.swift` (9 -> 10). DTO shape is unchanged; no `LilaCacheDTOFormat.version` or `diskFormatVersion` bump needed.

### Standard Library, Tests, Examples & Documentation

- Update `LilaStandardLibrary/`, `Tests/`, `Examples/`, `README.md`, `docs/LANGUAGE_REFERENCE.md`, and all affected `docs/language/*.md`: `SIDE_EFFECTS`, `STRICTNESS_LEVELS`, `CLOSURES`, `TYPESPECS_AND_GENERICS`, `INVOCATIONS_AND_THREADS`, `PARALLEL`, `PARALLEL_PIPE`, `CHANNELS`, `STANDARD_LIBRARY`, plus `BORROWING_AND_LIFETIMES`, `FORWARD_PIPE`, `POINTERS_AND_OWNERSHIP`, `SYNCHRONIZED_OBJECTS`, `WHERE_MODULES`.
- Update the `SIDE_EFFECTS.md` anchor link in `docs/LANGUAGE_REFERENCE.md`: `#8-adaptive-generic-side-effects-sideeffectsbase-adapts` -> `#8-adaptive-generic-side-effects-effectsbase-adapts`.
- Replacements must be token-aware: do **not** rewrite public/internal API names containing `sideEffects` (`reflect.sideEffects`, `ReflectSideEffect`, `LilaAnnotations.sideEffects`, etc.) or historical `Prompts/` / `Reports/` content.
- Add negative parser tests verifying migration errors for `@sideEffects(...)`, `@forbidSideEffects(...)`, and old `@allow(*SideEffects)` IDs (assert exact error kind/message and `SourceSpan`).
- Update reflection assertion tests/examples (`Tests/LilaComptimeTests.swift`, `Tests/LilaStdlibTests.swift`, `Tests/LilaCheckedConversionsAndAllowTests.swift`, `Examples/comptime_and_reflection.lila`) from `"sideEffects"` to `"effects"`.
