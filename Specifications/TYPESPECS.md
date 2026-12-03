# LILA – Type Specifications (Typespec)

**Normative Language Specification — revised 2026-12-02**

This document is the original typespec specification, updated with the design decisions settled across subsequent language revisions and rewritten in current LILA syntax. All descriptions and rationale from the original instructions are deliberately retained, even where they are somewhat redundant from a purely technical or implementation point of view.

Revision notes (what changed relative to the original draft text):

- Block delimiters use curly braces (`{ ... }`) rather than `... end`, and `func` is now `fn`.
- Integer and floating-point primitive types use fixed-width PascalCase names (`Int8`, `Int16`, `Int32`, `Int64`, `Int` = `Int64`, `UInt8`, `UInt16`, `UInt32`, `UInt64`, `Float32`, `Float64`, `Float` = `Float64`). There is no `usize` type, and the floating-point category typespec is named `FloatingPoint` because `Float` is the concrete `Float64` alias.
- Built-in typespecs now encompass both the five **sealed** numeric category typespecs (`SignedInt`, `UnsignedInt`, `Integer`, `FloatingPoint`, `Number`) and three **unsealed** behavioral typespecs (`Equatable`, `Comparable` returning `Int`, and `Hashable` returning `UInt64`), with compiler-registered conformances for built-in value types.
- Under **Complete Type Declarations** (`COMPLETE_TYPE_DECLARATIONS.md`), external extensions (`extend`) and retroactive conformances were removed from the language. A type's conformances and implementations are always declared inline in its single declaration, and `sealed` is reserved exclusively for `sealed typespec` declarations (with optional `for TypeA, TypeB` allow-list) rather than user-defined concrete types.
- Operator requirements now have finalized syntax (`operator <op>(params) -> ReturnType`) covering LILA's current operator set (including `div`, `mod`, `not`, `bitAnd`, `bitOr`, `bitXor`, `bitNot`, `shl`, `shr`; `!` was replaced by `not`).
- Behavioral typespecs also support field requirements (`let`/`var`), `mutating fn`, `@pure` / `@sideEffects(...)` effect contracts, and associated types (`type Element`, `type Element: Bound`, `T.Element`), while pure semantic/marker typespecs are written without a `= ...` body (`typespec ThreadSafe`).
- Foundational generics (type parameters, inference, monomorphization, generic typespecs, and associated types) were implemented alongside typespecs in this step and subsequently expanded with compile-time parameters and generic aliases in `GENERICS.md`.

---

## 1. Purpose

LILA uses **typespecs** as a unified mechanism for describing requirements, capabilities and categories of types.

The name `typespec` deliberately covers more than traditional object-oriented interfaces.

A typespec can describe:

- What functionality a type must provide.
- Which operations a type supports.
- Which category a type belongs to.
- Which properties a type satisfies.

Typespecs are used exclusively for compile-time type checking and generic constraints.

LILA does not initially support runtime polymorphism through typespecs.

There are no runtime interface objects or dynamic dispatch requirements. Because typespecs are strictly compile-time constraints rather than concrete value types, using a typespec name directly as the type of a variable, field, parameter, return value, or `newtype` underlying type (for example `let x: Container := ...`) is a compile-time error. Generic code constrained by typespecs is verified parametrically at declaration time and monomorphized statically at compile time.

---

## 2. Behavioral typespecs

A typespec can describe functionality that a type must implement.

```lila
typespec Container = object {
    fn count() -> Int
    fn isEmpty() -> Bool
}
```

A type can explicitly declare that it implements a typespec:

```lila
object Array<T> implements Container {
    ...
}
```

The compiler verifies that the type satisfies the requirements.

In current LILA, behavioral `object { ... }` typespecs support:

- **Associated types**: `type Element` or bounded `type Element: Constraint`.
- **Field requirements**: `[public] (let | var) name: Type` (no `private` modifier and no `:=` default values; a `var` requirement requires a `var` field, while a `let` requirement is satisfied by either `let` or `var`).
- **Method requirements**: `[@pure | @sideEffects(...)] [public] [mutating] fn name(params) [-> ReturnType]` (no `{ ... }` body and no `init`; a non-`mutating` requirement requires a non-`mutating` implementation, while a `mutating` requirement accepts either `mutating` or non-`mutating`).
- **Operator requirements**: `[@pure | @sideEffects(...)] [public] operator <op>(params) -> ReturnType` (no `{ ... }` body).

Inside `object` and `synchronized object` declarations, members default to `private`, so members intended to satisfy behavioral typespec requirements must be declared `public`. Where `@pure` or `@sideEffects(...)` annotations are present on a requirement, the implementing member must be at least as restrictive (`implEffects ⊆ reqEffects`, and `@pure` when required).

A typespec is not a base class. Implementing a typespec does not imply inheritance or any runtime relationship.

---

## 3. Type categories

Typespecs can also describe categories of types rather than required object functionality.

For example, LILA pre-defines the fixed-width numeric hierarchy using type categories (with `FloatingPoint` naming the floating-point category so it does not collide with the built-in `Float` alias for `Float64`):

```lila
// Conceptual built-in numeric category hierarchy:
// SignedInt     = Int8 | Int16 | Int32 | Int64
// UnsignedInt   = UInt8 | UInt16 | UInt32 | UInt64
// Integer       = SignedInt | UnsignedInt
// FloatingPoint = Float32 | Float64
// Number        = Integer | FloatingPoint
```

These typespecs describe membership in a category.

This allows generic functions to constrain their type parameters:

```lila
fn calculate<T: Number>(a: T, b: T) -> T
```

The compiler determines whether the supplied type satisfies the constraint.

---

## 4. Hierarchical typespecs

Typespecs can extend and combine other typespecs.

Two fundamental composition operations are supported (with `&` binding tighter than `|`, and parentheses `( ... )` available for explicit grouping):

### Intersection: `&`

A type must satisfy both specifications.

```lila
typespec Sequence = Container & Iterable
```

A `Sequence` must satisfy both `Container` and `Iterable`. Intersection can also combine a named typespec with an inline behavioral refinement (for example, `typespec RichContainer = Container & object { fn clear() }`).

### Union: `|`

A type can belong to either specification.

```lila
typespec Integer = SignedInt | UnsignedInt
```

An `Integer` belongs to either `SignedInt` or `UnsignedInt`. *(Union typespec compositions `A | B` are compile-time constraints, distinct from algebraic `union` value types; union typespecs cannot be named directly in `implements`, so types conform to one of their constituent typespecs instead.)*

### Transitive conformance

If a typespec extends another typespec, satisfying the more specialized typespec automatically satisfies its parent requirements.

For example:

- `Sequence` implies `Container`.
- `Integer` implies `Number`.
- `UnsignedInt` implies `Integer`.
- `SignedInt`, `UnsignedInt`, `Integer`, `FloatingPoint`, and `Number` also imply the built-in value typespecs `Equatable`, `Comparable`, and `Hashable` for built-in numeric types.

A type implementing `Sequence` does not need to separately declare that it implements `Container`. In fact, conformances must be unique: declaring both `Sequence` and `Container` on the same type is rejected as a duplicate conformance, while implementing two independent typespecs that share a common ancestor (diamond refinement, such as `A = Base & X` and `B = Base & Y`) is permitted.

---

## 5. Explicit conformance

Types generally declare their typespec conformance explicitly.

```lila
object Array<T> implements Container {
    ...
}

object Tree<T> implements Container {
    ...
}
```

User-defined `object`, `synchronized object`, `struct`, `union`, and `newtype` declarations can all declare conformances inline with `implements`.

The compiler verifies conformance.

Benefits:

- Documents the capabilities and intended classification of a type.
- Makes conformance explicit rather than accidental.
- Provides clear compiler diagnostics.
- Makes the relationship between types and typespecs easier to understand.

Structural similarity alone does not automatically establish explicit conformance. Even if an object defines every method or operator required by a behavioral typespec, omitting `implements` means it does not conform to that typespec and will be rejected by generic constraints requiring it.

---

## 6. Compiler-defined and user-defined types

Not all types need to have the same extensibility rules.

### Compiler-defined types

Fundamental types and their built-in classifications are controlled directly by the compiler.

Specifically, the compiler centrally registers the built-in numeric categories and built-in value-type conformances:

| Built-In Types | Compiler-Registered Conformances |
|---|---|
| `Int8`, `Int16`, `Int32`, `Int64` (`Int`) | `Equatable`, `Comparable`, `Hashable`, `SignedInt`, `Integer`, `Number` |
| `UInt8`, `UInt16`, `UInt32`, `UInt64` | `Equatable`, `Comparable`, `Hashable`, `UnsignedInt`, `Integer`, `Number` |
| `Float32`, `Float64` (`Float`) | `Equatable`, `Comparable`, `Hashable`, `FloatingPoint`, `Number` |
| `String`, `Bool` | `Equatable`, `Comparable`, `Hashable` |

The built-in numeric classification cannot be freely redefined or manually implemented by users (`cannotRedefineBuiltInTypespec`, `cannotImplementSealedTypespec`).

### User-defined types

Library authors can define their own typespecs and have their types implement them (and can also implement the compiler-provided behavioral typespecs `Equatable`, `Comparable`, and `Hashable`).

```lila
typespec Comparable = object {
    fn compare(other: Self) -> Int
}
```

A user-defined type can implement it inline:

```lila
object Version implements Comparable {
    public let major: Int
    public let minor: Int

    public fn compare(other: Self) -> Int {
        if self.major < other.major { return -1 }
        if self.major > other.major { return 1 }
        if self.minor < other.minor { return -1 }
        if self.minor > other.minor { return 1 }
        return 0
    }
}
```

### Additional conformance for existing types

In the original draft of this specification, it was noted that libraries might also want to introduce additional typespec conformance for existing types, including built-in types, where permitted (for example, declaring that `UInt32` implements `Comparable`), while preventing conflicting or duplicate conformance declarations.

In LILA's settled design (**Complete Type Declarations** — see `COMPLETE_TYPE_DECLARATIONS.md`), external extensions and retroactive conformances were deliberately disallowed:

- For **built-in types**, common conformances (`Equatable`, `Comparable`, `Hashable`, and the numeric hierarchy) are registered centrally by the compiler, and built-in types cannot be extended retroactively by user code.
- For **user-defined types**, every conformance and implementation must be declared inline in the type's own single declaration.

This preserves locality, discoverability, and sound isolation analysis across modules without losing built-in support for `Equatable`, `Comparable`, and `Hashable`.

---

## 7. Extensibility and sealed types

Extensibility should generally be permitted, but restrictions should be possible.

Historically, two separate concepts were considered:

**Sealed types:**

A type that prohibits external declarations of additional typespec conformance.

**Sealed typespecs:**

A typespec that restricts which types are allowed to implement it. This is particularly useful for compiler-controlled categories such as fundamental numeric classifications, and neither restriction was intended as the default for ordinary user-defined types.

In LILA's current design (`COMPLETE_TYPE_DECLARATIONS.md`), **every** user-defined type is complete in one place and closed against external extensions by construction:

- Because no external `extend` declarations exist in the language, placing `sealed` on `object`, `struct`, `union`, or `newtype` declarations is redundant and is rejected at parse time.
- The `sealed` modifier is reserved exclusively for **`sealed typespec`** declarations.

A `sealed typespec` can specify an explicit `for` allow-list of permitted base type names (including dotted module-qualified paths):

```lila
sealed typespec KernelHandle for DeviceHandle, PipeHandle = object {
    fn close()
}
```

Only types named in the `for` list are permitted to implement a `sealed typespec`; a `sealed typespec` without a `for` list allows no user implementations. Ordinary (non-sealed) `typespec` declarations remain open for any user-defined type to implement inline via `implements`.

---

## 8. Typespecs and generics

Typespecs provide the constraints for generic parameters.

```lila
fn calculate<T: Number>(a: T, b: T) -> T
```

The compiler verifies that `T` satisfies `Number`.

Typespec constraints are part of ordinary static type checking.

They do not require runtime checks or comptime execution.

### Generic typespecs

Typespecs support generic type parameters (note: typespecs take type parameters only, whereas generic `fn`, `struct`, `object`, `union`, and `alias` declarations can also accept `comptime` parameters; see `GENERICS.md`).

For example:

```lila
typespec Container<T> = object {
    fn get(index: Int) -> T
}
```

This allows specifications to describe relationships involving particular types.

Generic typespec conformance is also supported:

```lila
object Array<T> implements Container<T> {
    ...
}
```

The compiler checks the conformance for the relevant generic type arguments. Generic functions can also infer type arguments from constrained parameters (for example, inferring `E` from `<E, C: Container<E>>` when passed a concrete `C` implementing `Container<Int>`).

*(Note: Although the original intent of this step was to introduce typespecs first and generics later, foundational generics—type parameters, inference, monomorphization, generic typespecs, and associated types—were implemented together with typespecs and subsequently expanded in `GENERICS.md`.)*

---

## 9. Associated types

Typespecs support associated types.

An associated type allows a typespec to describe a type relationship without requiring the type to be specified as a generic parameter.

For example:

```lila
typespec Iterable = object {
    type Element

    fn iterator() -> Iterator<Element>
}
```

Associated types can also carry a typespec constraint (for example, `type Element: Number`), and generic functions can project them as `C.Element` or `Self.Element`.

A conforming type supplies its associated type inline:

```lila
object Array<T> implements Iterable {
    type Element = T

    ...
}
```

Associated types are useful when a type naturally determines another type.

They are supported by the language's type system alongside basic typespecs and generics.

---

## 10. Operator requirements

Typespecs can require operators.

For example, a numeric or algebraic typespec might require addition and multiplication.

Operators are treated as language-level operations that participate directly in typespec conformance. The compiler verifies that the required operators exist (either as built-in operators on primitive types or as `public operator` declarations on user-defined `object`s) and have compatible signatures.

Operator requirements do not need a separate abstraction mechanism.

In current LILA, the operator requirement syntax is:

```lila
typespec Addable = object {
    operator +(a: Self, b: Self) -> Self
}

typespec Negatable = object {
    operator -(v: Self) -> Self
}
```

Supported overloadable operator tokens in `operator` requirements and implementations are:

- **Binary**: `+`, `-`, `*`, `/`, `div`, `mod`, `++`, `==`, `!=`, `<`, `<=`, `>`, `>=`, `bitAnd`, `bitOr`, `bitXor`, `shl`, `shr` (requires 2 parameters, at least one of type `Self`, and a non-`Void` return type).
- **Unary**: `-`, `not`, `bitNot` (requires 1 parameter of type `Self` and a non-`Void` return type).

Operator requirements may also carry `@pure` or `@sideEffects(...)` annotations. Inside generic bodies constrained by a typespec with operator requirements, ordinary infix/prefix operator syntax (`a + b`, `-v`) type-checks against those requirements and lowers statically during monomorphization.

---

## 11. Semantic properties

Some typespecs describe properties that cannot be established merely by checking available functions.

For example:

- `Comparable`: Comparison should follow a consistent ordering.
- `ThreadSafe`: Concurrent access must be safe.
- `Serializable`: Serialization must preserve the intended data.
- `Hashable`: Hashing must be consistent with equality.

The compiler can verify structural requirements, but it cannot necessarily prove these semantic guarantees.

The design distinguishes between:

1. Properties the compiler can verify.
2. Properties the programmer promises to uphold.

Explicit conformance to a semantic typespec represents a programmer's promise when the compiler cannot prove the property. Pure semantic / marker typespecs with no structural requirements are written without a `= ...` body:

```lila
typespec ThreadSafe
typespec Serializable
```

Marker typespecs are strictly nominal: two distinct marker typespecs are never equivalent, and conformance must always be declared explicitly via `implements`. Meanwhile, `Equatable`, `Comparable`, and `Hashable` are compiler-defined behavioral typespecs whose structural method/operator signatures are verified by the compiler while their algebraic/semantic laws (reflexivity, antisymmetry, transitivity, hash-equality consistency) remain programmer obligations for user-defined types.

Compiler-known properties can receive additional compiler verification.

---

## 12. External conformance and implementation conflicts

In the original draft specification, external conformance declarations (`extend`) were considered so that a library defining a typespec (such as `Comparable`) could retroactively declare that an existing built-in or library type implements it:

```lila
// Historical draft syntax (not part of current LILA):
// extend UInt32 implements Comparable
```

To avoid conflicting declarations under such a model, the original specification laid down strict coherence rules:

- A particular type can implement a particular typespec only once.
- Conformance declarations must have a clear owning module.
- A module may declare conformance if it owns either the type or the typespec.
- Duplicate and conflicting declarations are compile-time errors.
- Overlapping conditional conformance should initially be prohibited.

These restrictions were designed to prevent unrelated libraries from independently declaring conflicting implementations for the same type.

In LILA's current architecture, this conflict problem is solved cleanly at its root by **Complete Type Declarations** (`COMPLETE_TYPE_DECLARATIONS.md`):

1. **No external conformance declarations (`extend`)**: All conformances for a user-defined type must live inside that type's own single declaration, giving every conformance exactly one unambiguous owner (the type definition itself) and eliminating cross-module orphan or conflicting-instance errors altogether.
2. **Built-in conformances are centrally registered**: Built-in types (`Int8`–`UInt64`, `Float32`, `Float64`, `String`, `Bool`) carry compiler-registered conformances to `Equatable`, `Comparable`, `Hashable`, and the numeric hierarchy, rather than relying on user-level `extend` blocks.
3. **Uniqueness still enforced**: Even within a single type declaration's `implements` list, duplicate conformances and transitive duplicates (for example implementing both `Sequence` and `Container`) remain compile-time errors, while diamond refinement paths sharing a common ancestor remain allowed.

---

## 13. Comptime and typespecs

Typespecs and comptime are separate language concepts.

Typespec conformance is determined through ordinary static type checking.

LILA's `comptime` system (including `comptime` blocks, `comptime fn`, and read-only `reflect.*` inspection) runs separately after static type checking and typespec verification. Arbitrary comptime execution is not required to establish typespec conformance.

### Compile-time predicates

Typespecs may eventually support compiler-verifiable compile-time predicates.

For example, a specification could require a type to satisfy a particular size or representation constraint.

Such predicates should be introduced carefully.

Initially, typespec requirements are limited to:

- Required members (fields and methods, with optional `@pure` / `@sideEffects(...)` contracts).
- Required operators.
- Type relationships (including associated types and generic typespec parameters).
- Type category membership.
- Compiler-recognized properties (semantic marker typespecs and built-in value typespecs).

Arbitrary user-defined compile-time predicates can be considered later.

---

## 14. Design philosophy

The typespec system follows these principles:

1. **Unified abstraction:** One construct describes behavioral requirements, type categories and capabilities.
2. **Compile-time only:** No runtime polymorphism is initially required.
3. **Explicit conformance:** Types explicitly declare which typespecs they implement.
4. **Hierarchical:** Typespecs can extend other typespecs.
5. **Composable:** Intersection and union allow typespecs to be combined.
6. **Transitive:** Conformance to specialized typespecs implies conformance to their parent requirements.
7. **Compiler-verified:** The compiler checks that declared conformance is valid.
8. **Extensible within complete declarations:** Library authors can introduce new typespecs (including marker, behavioral, generic, and compositional typespecs) and have their types declare conformance to them inline.
9. **No inheritance:** Typespec conformance does not imply object inheritance or runtime relationships.
10. **Semantic clarity:** Structural requirements and semantic guarantees are distinguished.
11. **Static resolution:** Typespecs do not introduce runtime dispatch.

---

## Summary

LILA's typespec system is a unified, compile-time-only abstraction mechanism.

It combines ideas found in Rust traits, Haskell typeclasses, Swift protocols, Nim concepts and C++ concepts, while deliberately avoiding the complexity of runtime polymorphism, external/orphan conformance conflicts, and more elaborate implementation systems.

The central idea is:

**A typespec describes what a type must provide or what category it belongs to. A type explicitly declares conformance in its own complete declaration, and the compiler verifies it.**
