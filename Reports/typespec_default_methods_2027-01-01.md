# Typespec Default Methods — Implementation Report (2027-01-01)

Prompt: [Prompts/typespec_default_methods_2027-01-01.md](../Prompts/typespec_default_methods_2027-01-01.md)

## Summary

Implemented default implementations for behavioral typespec members across the parser, module resolver, type checker, IR lowerers, comptime, C backend, and standard built-ins.

- **Syntax & AST/cache:** Added optional default bodies to method/operator/static-method typespec members, with block and explicit-return `= expr` forms; rejected v1 exclusions (field/static-let defaults, default parameters, method-level `where`, `init`/`deinit`/visibility modifiers). Updated AST rewriters, hashable identity, and cache DTOs; bumped cache schema version.
- **Compilation model:** Each default body is lowered to a hidden generic helper in its declaring module, with `Self`/`self` rewritten to an abstract constrained receiver. This gives declaring-module name resolution (including private helpers), static monomorphization, zero runtime dispatch, reflection/comptime/C parity, and effect specialization per implementor.
- **Resolution:** Added effective-default collection with refinement overlay, shared-ancestor deduplication, sibling conflict detection, union meet semantics, explicit-override precedence, and conforming-type-kind restrictions (newtype field-free/mutating, union mutating, synchronized monitor rules).
- **Dispatch:** Method/static/operator call fallbacks invoke hidden helpers through ordinary generic specialization; unannotated defaults defer effect checking to concrete specialization and are validated against implementor headers/contracts even when unused. Built-in `Equatable` supplies `!= = not (a == b)` unless explicitly/built-in overridden. Synchronized objects materialize checked wrapper methods that run inside the monitor lock and are injected into lowering.
- **Reflection:** Qualified inherited/default and explicit object/union methods now resolve for `reflect.sideEffects`, `reflect.params`, and `reflect.returnType`, exposing logical params without the lowered receiver.
- **Docs/tests:** Updated `LANGUAGE_REFERENCE.md`, `TYPESPECS_AND_GENERICS.md`, `SIDE_EFFECTS.md`, and `STRICTNESS_LEVELS.md`; added `Tests/LilaTypespecDefaultMethodsTests.swift` covering the positive/negative matrix, cross-module private helpers, reflection, comptime, and C-backend parity.

## Findings

- Extra `@strictness(laborious)` diagnostics must not be emitted against hidden helpers or implementing types; helper checks are exempted while actual effect/purity violations remain errors.
- Local types required the helper's abstract `Self` parameter to conditionally allow locality (`<local? __Self: Spec>`), except where mutating receivers, associated types, or Escapable-implying specs require a non-local parameter. Local object/struct defaults work; local structs declared inside a function still hit an existing local-nominal lookup limitation unrelated to defaults.
- Synchronized objects cannot pass their receiver to free generic helpers (monitor/view restrictions), so defaults are inlined into checked wrapper methods and invoked through normal synchronized method dispatch.
- Reflection of an explicit/default instance method requires a real lowered function body; explicit methods use a reflection alias mapped by the IR lowerer, while default helpers use their monomorphized function.
