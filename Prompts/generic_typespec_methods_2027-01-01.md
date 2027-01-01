# LILA Generic Method Requirements in Typespecs Specification (Tier 2) — Implementation Prompt

**Status:** Implemented prompt archive (adapted from the user's draft Tier 2 specification)
**Date:** 2027-01-01

## Goal

Implement compile-time generic method requirements and generic default implementations on behavioral and sealed `typespec` declarations:

- Allow `fn`, `mutating fn`, `take fn`, and `static fn` typespec requirements to declare trailing generic type parameters, `<local? U>`, and `comptime` parameters (`fn visit<T: Formattable>(item: T) -> Void`, `fn drainBatch<S: Sink<Elem>, comptime BatchSize: Int>(...)`, `static fn build<T: Formattable>(value: T) -> Self`).
- Enforce exact alpha-equivalent conformance against implementing generic methods (receiver/static mode, generic arity/order/kind layout, `local?` polarity, canonical bounds, value/return signature, ownership modes, `@lifetime`, explicit effect contracts).
- Support generic requirement composition (`A & B` conflicts, `A | B` dispatch), constrained generic calls with inference/explicit/partial leading method type arguments, requirement parameter labels, `|>`, `invocation`, expected-return inference, and monomorphized zero-dispatch specialization.
- Support optional default bodies on generic typespec requirements via the Tier 2/default-method helper pipeline.
- Keep operators non-generic in typespecs, reject default parameter values/method-type-parameter shadowing/invalid `<local?>` forms, and preserve `@effects(<Base>, Adapts)` Category (2) behavior including explicit-contract checks on generic method/static specializations.

## Explicit Exclusions

- `std.parallel.batch` remains a separate deferred module/specification; no standard-library declarations were changed.
- Contravariant bound-weakening (`<T: Comparable>` implemented as `<T>`) is deferred; exact canonical alpha-equivalent bounds are required.
- First-class bound generic requirement method values and `invocation Type.method<...>(...)` for static generic methods remain unsupported (matching Tier 1).

## Adaptations / Clarifications Resolved During Implementation

- **AST/cache:** Added `typeParams: [LilaTypeParam]` to `LilaTypespecMember.method`/`.staticMethod`; updated AST visitors/rewriters, cache DTOs (schema `20 -> 21`), reachability, substitution, capabilities, conformance, and default helpers.
- **Generic `take` normalization:** When a requirement's `take` parameter uses an enclosing typespec type parameter and that parameter resolves to a concrete `Copyable` type, a non-`take` implementing parameter satisfies conformance (matching generic `take` call-site normalization). Method-local generic `take U` remains an exact match unless `U` is concretely copyable; concrete copyable requirements continue to reject `take`.
- **Conformance variance:** Alpha-normalization is applied to generic parameter lists/bounds/signatures; existing non-generic ownership/sub-contracting rules (effect subset, lifetime sub-contracting, `mutating fn` accepted by generic `fn`, `take fn` exactness, return assignability) are preserved rather than replaced.
- **Generic defaults:** Supported for generic method requirements. Hidden helpers use type-parameter order `[enclosing spec params..., hidden self, method params...]`; instance/static default dispatch infers/forwards method type arguments, reflection uses a generic method-reference stub, and synchronized-object generic defaults synthesize a concrete checked wrapper on demand. Generic default helpers are skipped in the non-call implementor-header effect validation pass because specialization requires call-site method arguments.
- **Composition:** Intersections validate same-name generic requirements at declaration time and report `conflictingConformance`; unions retain only alpha-equivalent generic requirements and merge effect annotations.
- **Constrained generic dispatch:** `T.method<...>` module resolution now produces `.genericMethodCall` for active type parameters; abstract instance/static call checking infers/validates method args, emits `.genericMethodCall` with resolved arguments, supports requirement labels/`|>`/expected-return inference, and extends `TypespecCallSanitizer` plus `TypeSubstitutionRewriter` for `.genericMethodCall`/`.qualifiedGenericCall`.
- **Invocation:** Constrained abstract requirement instance calls populate invocation capture metadata and specialize through concrete generic-method invocation (static generic invocation remains unsupported).
- **Adapts explicit contracts:** Generic method specializations with `@effects(<Base>, Adapts)` are checked against explicit generic requirement contracts at concrete specialization (instance and static), preserving lazy contract-use diagnostics.

## Verification

- Added `Tests/LilaGenericTypespecMethodsTests.swift` covering pipeline dispatch with VM/C parity, comptime requirements, static explicit/inferred dispatch, alpha-equivalent self-referential/associated bounds, `&`/`|` composition, labels, pipe, invocation, generic defaults (instance/static/reflection/synchronized), Adapts positive/rejection, parser/declaration diagnostics, and cache DTO roundtrip.
- Updated `docs/LANGUAGE_REFERENCE.md`, `docs/language/TYPESPECS_AND_GENERICS.md`, `docs/language/GENERIC_METHODS.md`, `docs/language/STATIC_MEMBERS.md`, and `docs/language/SIDE_EFFECTS.md`.
