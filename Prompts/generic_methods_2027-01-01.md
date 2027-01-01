# LILA Generic Methods Specification (Tier 1) — Implementation Prompt

**Status:** Implemented prompt archive (adapted from the user's draft Tier 1 generic-methods specification)
**Date:** 2027-01-01

## Goal

Implement compile-time generic instance methods on LILA `object`, `local object`, `isolated object`, `synchronized object`, and `union` declarations:

- `fn`, `mutating fn`, and `take fn` instance methods may declare trailing method type/comptime parameters after the method name, e.g. `public fn map<U, comptime N: Int>(...) -> U`.
- Support call-site `<...>` inference and explicit type arguments (`receiver.method<T>(...)`, partial leading explicit arguments with remaining parameters inferred), pipe-forward calls (`|>`), and deferred `invocation receiver.method<T>(...)` targets.
- Support generic method declarations on generic and non-generic owners, local object/union declarations, method-level `where` modules, `@lifetime`, `@effects(<Base>, Adapts)`, `comptime` parameters/control flow inside method bodies, receiver auto-deref through borrows/pointers/sync handles, and `containsSync` union receiver/instantiation rules.
- Keep generic methods monomorphized with zero runtime dispatch and integrate them with reflection and compilation cache serialization.

## Explicit Exclusions (Tier 2 / Deferred)

- Generic `fn init`, `deinit`, or custom `operator` declarations.
- Generic requirements/default implementations on behavioral `typespec` declarations.
- First-class bound generic method values (e.g. `obj.method<...>` as a closure/function value).
- Generic methods on ordinary `struct`/`newtype` (they have no author-declared methods).

## Adaptations / Clarifications Resolved During Implementation

- **Static generic methods:** Existing `static fn` syntax already supports method type parameters and first-class function values; explicit method arguments on generic owners bind the method's own parameters while owner arguments come from `Owner<Args>` or inference. Added parsing/type-checking for `Owner<Args>.method<MethodArgs>(...)` via a dedicated AST/cache node.
- **Partial explicit method type args:** Unlike free-function calls, generic instance/static method calls allow leading explicit method type arguments with remaining method parameters inferred (`x.f<A>(...)`).
- **Capture avoidance:** When a method type parameter has the same spelling as a caller's generic type parameter on the receiver's owner type (`Wrap<U>.id<U>` inside generic `fn f<U>`), owner substitution alpha-renames colliding method type parameters so method arguments cannot capture caller type arguments.
- **Synchronized objects:** Specialized generic methods are checked inside the monitor context and validated against monitor no-borrow/@effects rules; synchronized-default wrapper injection skips unspecialized generic templates.
- **Generic unions containing sync:** Specialized generic union methods revalidate `@lifetime(self)` derivation against the concrete sync-bearing owner type.
- **Reflection:** `reflect.params`/`returnType`/`sideEffects` on a generic method template uses the declaration signature (including method type parameter names) through an IR reflection-stub alias.
- **Invocation:** Method invocation targets capture receiver + arguments eagerly in a synthesized unboxed invocation struct; read-only, mutating, and consuming receivers are supported, and target effects (including `Adapts` summaries) are stamped into the callable rather than charged at construction.
- **Diagnostics:** Generic `init`/`deinit`/operator declarations get explicit parse errors; method type parameter shadowing of owner/enclosing type parameters, associated types, `Self`, builtins, or outer type parameters is rejected as `duplicateTypeParameter`.
- **Cache/schema:** Added AST/DTO nodes for `genericMethodCall` and `qualifiedGenericCall`; bumped cache schema version `19 -> 20`.
