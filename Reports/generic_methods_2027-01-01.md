# Generic Instance Methods (Tier 1) — Implementation Report (2027-01-01)

Prompt: [Prompts/generic_methods_2027-01-01.md](../Prompts/generic_methods_2027-01-01.md)

## Summary

Implemented Tier 1 generic instance methods (`fn`, `mutating fn`, `take fn`) on `object`, `local object`, `isolated object`, `synchronized object`, and `union` declarations, with method-level type/comptime parameters, inference/explicit/partial leading explicit arguments, pipes, invocation targets, `Adapts`, `@lifetime`, `where` helpers, reflection, and compilation-cache support.

### Parser, AST, Module System & Cache
- Added method generic parameter parsing on object/union methods (plus explicit parser diagnostics for forbidden generic `fn init`, `deinit`, and custom `operator` declarations).
- Added AST/cache DTO expression nodes `.genericMethodCall` and `.qualifiedGenericCall`; bumped cache schema version `19 -> 20`; updated visitors, rewriters, diagnostics anchors/signatures, reachability, module expression/type resolution, and all exhaustive compiler switches.
- Preserved legacy `.genericCall` AST shape for dotted generic calls (`Mod.f<T>(...)`); module resolution converts dotted paths rooted at a local variable/parameter into `.genericMethodCall` so `obj.method<T>(...)` works without breaking module/function/static-explicit calls.
- Added parsing/type-checking for `Owner<Args>.method<MethodArgs>(...)`; explicit method arguments on static generic methods bind the method's own type parameters while owner arguments come from prebound `Owner<Args>` or inference.

### Type Checking & Monomorphization
- Added `Sources/LilaCompiler/LilaTypeChecker/GenericMethods.swift` with generic method call preparation, type inference, specialization, body checking/elaboration, `Adapts` summary finalization, and owner declaration injection.
- Type parameters on methods are resolved, constraint-validated, and rejected when shadowing enclosing/owner parameters, associated types, `Self`, or built-ins (`duplicateTypeParameter`).
- Generic method templates remain in checked object/union templates for lookup but are skipped in ordinary lowered declarations and owner monomorphization; concrete calls specialize to internal `method__mono<...>` methods, injected into object/union declarations before/after comptime evaluation.
- Captured owner-type substitution now alpha-renames colliding method type parameters when the caller's owner argument has the same spelling, preventing method type arguments from capturing caller type arguments.
- Added specialized-method caches to `ProgramCheckState` and speculative snapshots.
- Preserved method receiver mode, effects/Adapts, `@lifetime`, purity, visibility, `where` modules, `callable` bounds, strictness aggregation, synchronized monitor validation, isolated/link rules, and `containsSync` union specialization revalidation (`@lifetime(self)` rejection on concrete sync-bearing owners).
- Fixed synchronized-object default wrapper injection to skip unspecialized generic method templates so IR lowering never sees abstract method type parameters.
- Extended `TypeSubstitution` / module resolution for generic method calls inside generic bodies.

### Invocation & Reflection
- Implemented `invocation receiver.method<T>(...)` capture synthesis for read-only, mutating, and consuming receivers, including local borrow provenance, link/isolated/local-return checks, and stamped effects (including `Adapts` summaries). Mutating captures use local `mut` borrows; consuming receivers transfer ownership; eager argument/default evaluation reuses normal method checking.
- Reflection (`reflect.params`, `returnType`, `sideEffects`, annotations) now works on generic method templates (including concrete generic owners with owner arguments substituted) via a synthetic metadata alias/stub.

### Tests & Documentation
- Added `Tests/LilaGenericMethodsTests.swift` covering inference/explicit/partial/default/pipe/where/comptime, mutating/consuming/pointer auto-deref receivers, generic-owner capture avoidance, union/local types, `@lifetime`, static explicit/prebound generic methods, `Adapts` + invocation, synchronized/isolated objects, reflection, cache DTO roundtrips, and negative diagnostics/forbidden forms.
- Added `docs/language/GENERIC_METHODS.md`, updated `docs/LANGUAGE_REFERENCE.md`, `TYPESPECS_AND_GENERICS.md`, `SIDE_EFFECTS.md`, `INVOCATIONS_AND_THREADS.md`, `ISOLATED_OBJECTS.md`, and `SYNCHRONIZED_OBJECTS.md`.

## Findings & Resolved Ambiguities

- **Partial explicit method arguments:** Method calls accept leading explicit type arguments while inferring remaining method parameters, unlike free-function strict explicit counts; static generic methods follow the same rule.
- **Static owner generics:** Explicit `<...>` after `Type.method` never consumes owner type parameters; `Owner<Args>.method<MethodArgs>` uses a dedicated qualified generic call node.
- **Reflection metadata stubs:** Reflecting a generic method template cannot reference a lowered method; a placeholder IR stub alias plus `instantiatedFunctions` metadata preserves the declared generic signature.
- **Invocation static targets:** Instance generic methods work as invocation targets; static generic method invocation is intentionally not enabled in Tier 1 and documented as such.
- **Diagnostic-span bug logged:** Early union/object validation errors still attach stale stdlib spans; recorded in `docs/CODE_HEALTH.md` along with reflection-stub and invocation-resolution duplication debt.
