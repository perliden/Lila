# LILA Default Methods on Behavioral Typespecs

## Original Request

Implement default implementations for behavioral `typespec` / `sealed typespec` members (`fn`, `mutating fn`, `take fn`, `static fn`, operators) with zero runtime dispatch, seamless overriding, diamond/refinement conflict handling, declaring-module name resolution, effect/lifetime soundness, `@strictness` declaration-site checking, reflection, `comptime` and C-backend parity.

The full design draft covered syntax, overriding/conflict rules, encapsulation, all conforming type kinds, effects/purity, lifetimes, reflection/recursion, a positive/negative test matrix, documentation updates, and v1 exclusions (generic default method bodies, method-level `where` clauses, default `static let` initializers, and default `Formattable.toString()`).

## Clarifications Resolved Before Implementation

1. **Struct/newtype inheritance:** Structs and newtypes receive inherited defaults as real public members but gain no author-written methods in v1 (no explicit overrides). Newtype defaults must be field-free. Structs satisfy field requirements with their public fields.
2. **Requirement vs. default annotation:** Annotations on a defaulted declaration constrain the interface and every override; an unannotated default stays effect-agnostic at the interface and specializes per implementor.
3. **Refinement/merging:** Re-declaring a member without a body retains an inherited default with the refined contract. A composite with two distinct defaults remains a valid bound; implementors must override or a refining typespec must resolve it. Conflicts are by declaration provenance, not body text.
4. **Union typespecs:** Defaults follow ordinary union member rules; all branches must supply the member and contracts merge. Branch bodies do not conflict directly.
5. **Replaced defaults:** No `super`/parent-default call syntax; overrides replace bodies completely. Shared logic goes in module helpers.
6. **Field mutation:** Default bodies may assign only `var` field requirements; `let` requirements stay read-only inside defaults (including on structs).
7. **Built-in/stdlib scope:** Built-in `Equatable` gains the `!=` default; compiler-provided primitive/structural operators remain authoritative. Broad stdlib migration is deferred.
8. **Validation timing:** Body-local errors at the typespec; implementor-dependent failures at `implements` (concrete) or specialization/first use (generic), citing both.
