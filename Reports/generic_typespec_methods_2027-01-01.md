# Generic Typespec Method Requirements (Tier 2) — Implementation Report (2027-01-01)

Prompt: [Prompts/generic_typespec_methods_2027-01-01.md](../Prompts/generic_typespec_methods_2027-01-01.md)

## Summary

Implemented Tier 2 generic method requirements and generic default implementations on behavioral/sealed typespecs across parser, module resolution, type checking, conformance, composition, constrained dispatch, substitution/sanitization, defaults, effects/Adapts, cache DTOs, and tests.

### Parser, AST & Resolution
- Extended `LilaTypespecMember.method`/`.staticMethod` with method-level `typeParams`; parser accepts trailing generic/comptime parameter lists, rejects generic `operator` requirements, and continues rejecting default parameter values.
- Resolved method generic parameters in module resolution and type resolution with enclosing typespec type parameters/associated types in scope; rejects shadowing (`duplicateTypeParameter`), validates `<local?>` bounds and pointer/ownership signatures (`view U` on bare `<local? U>`, bare single pointers requiring `take`, etc.), and validates method generic bounds.
- Updated AST visitors/rewriters, reachability collection, cache DTOs (`LilaCacheLilaTypespecMemberDTO` schema bump `20 -> 21`), structural fingerprinting/pattern switches.

### Conformance, Composition & Capabilities
- `FlattenedRequirements` carries method `typeParams`; flattening substitutes enclosing spec args/`Self` and resolves associated types in bounds/signatures.
- Added alpha-equivalence matching/normalization (`TypespecGenericMethods.swift`): exact generic arity/order/kind layout, `local?` polarity, canonicalized bounds (transparent named-typespec expansion, `&`/`|` reordering, Callable effect normalization), positional alpha-renaming (including self-referential bounds), and matching receiver/static mode, ownership modes, parameter/return signature, lifetime, and effect contracts.
- Preserved existing variance/lifetime/effect sub-contracting; normalized enclosing generic `take` parameters to by-value when substituted with concrete `Copyable` types (while method-local generic `take` remains exact).
- `TypespecCapabilities` preserves/substitutes method `typeParams`; intersections validate same-name generic requirement equivalence at declaration time (`conflictingConformance`); union dispatch retains only alpha-equivalent generic requirements and merges effect contracts.
- Added Adapts explicit-contract checks for specialized generic instance/static implementations against conforming requirement contracts.

### Constrained Dispatch, Substitution & Invocation
- `checkMethodCallExpr` threads explicit method type arguments and expected return type into abstract instance/static requirement calls; `prepareAbstractGenericMethodCall` infers/binds method arguments, validates generic constraints, substitutes parameters/returns, and sets generic-take flags.
- Emits `.genericMethodCall` for generic requirement calls (including active type parameter static calls resolved from `.genericCall`), records calls for template sanitization, and supports requirement parameter labels via `TypespecCallSanitizer` (now handling both `.methodCall` and `.genericMethodCall`).
- Extended `TypeSubstitutionRewriter` to rewrite static/instance `.genericMethodCall` targets and method type arguments, converting abstract static calls to concrete `.genericMethodCall` or generic-owner `.qualifiedGenericCall`.
- Supported constrained requirement-method `invocation` capture and concrete specialization; static generic invocation targets remain unsupported (Tier 1 limit).
- Generic default dispatch supports instance/static method type-argument inference and helper argument forwarding; generic default helper type parameters include method parameters.

### Tests & Documentation
- Added `Tests/LilaGenericTypespecMethodsTests.swift` (13 tests): pipeline VM/C parity, comptime method requirements, generic static explicit/inferred dispatch, alpha bounds/assoc/Self-ref/labels/pipe/composition, sealed/local/partial-leading dispatch, generic defaults VM/C parity (including reflection and synchronized-object defaults), mutating/take/static modes, constrained invocation, Adapts propagation/rejection, parser/conformance/dispatch diagnostics, and cache DTO roundtrip.
- Updated `docs/LANGUAGE_REFERENCE.md`, `docs/language/TYPESPECS_AND_GENERICS.md`, `docs/language/GENERIC_METHODS.md`, `docs/language/STATIC_MEMBERS.md`, and `docs/language/SIDE_EFFECTS.md`.

## Findings & Ambiguities

- **Generic `take` conformance:** Concrete object methods cannot declare `take` on copyable concrete types, so a `typespec Sink<In> { take fn accept(take item: In) }` implemented for `Int` requires normalizing the substituted generic `take` requirement to by-value when accepting a non-`take` implementation. Implemented using `LilaParam.isGenericTake` propagation.
- **Generic defaults vs header validation:** Generic default helpers cannot be specialized during the non-call implementor-header effect validation pass without concrete method type arguments; this pass skips generic method defaults (logged in `docs/CODE_HEALTH.md`).
- **Synchronized generic defaults:** Materialized synchronized-object default wrappers with method type parameters are still filtered from the bulk AST injector to avoid unspecialized templates, so generic defaults on synchronized objects synthesize and inject a concrete checked wrapper on demand at the first call specialization.
- **Stale spans:** New early validation errors (e.g., `<local?>` bound violations) can inherit the existing stale parser span issue for stdlib declarations (`docs/CODE_HEALTH.md` 2027-01-01 `[Bug]`). Parser/declaration diagnostics covered in tests assert non-nil spans; conformance errors use existing header-anchored behavior.
