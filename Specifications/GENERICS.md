# LILA – Generics Specification

**Normative Language Specification — revised 2026-12-02**

This document is the original generics specification, updated with the design decisions made during its review and rewritten in current LILA syntax. Descriptions and rationale from the original text are deliberately retained, even where they are redundant from a purely technical point of view.

Revision notes (what changed relative to the original text):

- `func` is now `fn`; `Int` is the standard 64-bit integer alias.
- **Compile-time parameters are always typed** (`comptime compare: (T, T) -> Bool`). The original example `comptime compare` had no type; see §5.3 and §5.5.
- **Supported compile-time value types** are fixed in §5.3 (see Decisions, §16).
- **Compile-time parameters are never inferred and must be given explicitly** (§9.2, §16).
- LILA now has **no external extensions or retroactive conformances**; a type declares everything, including `implements`, in its single declaration. Examples that previously said "`Array<T>` could implement `Container<T>`" now mean "the declaration of `Array<T>` says `implements Container<T>`" (§4, §11).
- `where` is now a reserved keyword used by the module system (function-associated modules and statement-level `where`). The conditional conformance syntax in §11 is a *future* feature and its final spelling must be reconsidered when it is designed.
- Generic aliases are implemented (§10).

---

## 1. Objectives

Generics allow developers to write reusable, type-safe code without sacrificing LILA's performance goals.

The generic system should support:

- Generic functions.
- Generic structs and objects.
- Multiple type parameters.
- Typespec constraints.
- Non-type compile-time parameters, particularly functions.
- Generic aliases.
- Compile-time type checking.
- Basic type inference.

The design should remain relatively simple and avoid unnecessary complexity.

An important principle is that generic abstractions should not introduce unnecessary runtime overhead.

## 2. Generic Functions

Functions can declare one or more type parameters.

Example:

```lila
fn identity<T>(value: T) -> T {
    return value
}
```

Multiple type parameters are supported:

```lila
fn pair<A, B>(first: A, second: B) -> Pair<A, B> {
    return Pair(first, second)
}
```

Type parameters are explicitly declared in the function signature.

The compiler checks the function body against the declared generic types. In plain terms: a generic body is checked **once, at its declaration**, using only what the declared constraints guarantee, and not re-checked per use. A body that is valid for every type allowed by the constraints is valid for every instantiation.

## 3. Generic Types

Structs and objects can have type parameters.

Example:

```lila
struct Pair<A, B> {
    first: A
    second: B
}
```

Another example:

```lila
struct Container<T> {
    value: T
}
```

This allows generic standard library types such as:

```lila
Array<Int>
Array<String>
Array<Person>
```

Generic types should integrate naturally with LILA's ordinary type system. A generic type is used everywhere an ordinary type is used (variables, fields, parameters, return types, other generic arguments), and an instantiated generic type is a normal type with a normal identity (§5.4).

## 4. Generic Constraints Through Typespec

Generic parameters can have constraints expressed through typespecs.

Example:

```lila
fn calculate<T: Number>(a: T, b: T) -> T {
    return a + b
}
```

Here, `T` must satisfy the `Number` typespec.

The compiler verifies at compile time that the supplied type implements the required typespec.

Characteristics:

- Constraints are checked at compile time.
- There are no runtime constraint checks.
- Typespecs define the requirements for generic types.
- Generic code can use functionality guaranteed by its constraints.

Constraints can be combined with `&` (all must hold) and `|` (either may hold), exactly as typespecs compose elsewhere: `fn f<T: Container & Comparable>(v: T)`.

Generic typespecs should also be supported.

Example:

```lila
typespec Container<T> = object {
    fn get() -> T
}
```

A type can implement a particular specialization of a generic typespec.

For example, the declaration of `Array<T>` could say `implements Container<T>`. Because LILA has no external extensions, conformance is always stated inside the type's own declaration:

```lila
object Box<T> implements Container<T> {
    private let value: T

    public fn get() -> T { return self.value }
}
```

Conformance is nominal: structural similarity never satisfies a constraint, `implements` must be written.

## 5. Generic Parameters

LILA supports two broad categories of generic parameters:

1. Type parameters.
2. Non-type compile-time parameters.

### 5.1 Parameter ordering

Type parameters must come before non-type compile-time parameters.

Example:

```lila
struct FixedBuffer<T, comptime capacity: Int> {
    ...
}
```

Rationale: type parameters can be inferred from ordinary arguments while compile-time parameters cannot (§9.2). Keeping the two groups separated gives every generic declaration the same predictable shape, and keeps explicit argument lists simple (types first, then compile-time values and functions).

### 5.2 Type parameters

Type parameters represent types used by the generic implementation. They may carry a typespec constraint (§4).

### 5.3 Non-type compile-time parameters

Non-type parameters provide compile-time values. They are introduced with the keyword `comptime` and **always carry an explicit type annotation**:

```lila
comptime capacity: Int
comptime compare: (T, T) -> Bool
```

Why the type is required: the compiler checks the supplied argument against the declared type at the point of use, and checks the generic body against the declared type at the point of declaration. Inferring the parameter's type from the first usage inside the body would let the body silently define the interface of the generic, would give poor error messages, and would make declaration-time checking impossible. An explicit type keeps the signature the single source of truth.

**Supported compile-time value types (initial):**

- Integer types (`Int`, `Int8` … `UInt64`).
- `Bool`.
- Function types, for functions.

Integer arguments must fit the declared integer type; a literal outside its range is a compile-time error. Other value types are not part of the initial scope. (Note: the current reference also describes `String`; see the "differences" report accompanying this specification.)

An especially important category is functions.

Example:

```lila
fn sort<T, comptime compare: (T, T) -> Bool>(array: Array<T>) {
    ...
}
```

A caller could provide different comparison functions:

```lila
sort<Int, ascending>(numbers)
sort<Int, descending>(numbers)
```

The selected function is known at compile time.

This enables:

- No runtime function selection overhead.
- Potential inlining and optimization.
- Different specializations based on the selected function.
- No requirement for runtime function-pointer indirection merely to select the implementation.

Inside the specialized body a call to a compile-time function parameter is lowered to a **direct call** of the chosen function, not a call through a function value.

Initially, prioritize support for:

- Named functions.
- Functions with explicitly declared parameter and return types.
- Functions that can be resolved at compile time.

The supplied function's actual type must equal the declared parameter type, after substituting the already-bound type parameters. For `comptime compare: (T, T) -> Bool` with `T = Int`, `ascending` must have type `(Int, Int) -> Bool`.

Passing generic functions themselves and functions with compile-time captures can be considered later. Passing a generic function (or a closure with captures) as a compile-time argument is a compile-time error in the initial version.

The compiler's internal representation of generic parameters should distinguish between:

- Type parameters.
- Compile-time value parameters.
- Compile-time function parameters.

This should allow additional parameter categories to be introduced later.

### 5.4 Type identity

All generic parameters contribute to type identity, including non-type compile-time parameters.

Consequently, two generic types with identical type arguments but different compile-time parameter values represent different specializations. For example `FixedBuffer<Int, 8>` and `FixedBuffer<Int, 16>` are distinct, non-interchangeable types.

The same principle applies to compile-time function parameters: `Sorter<Int, ascending>` and `Sorter<Int, descending>` are different types.

### 5.5 Compile-time parameters cannot be constraints

A compile-time parameter has a type, not a typespec constraint. Type parameters may be constrained (`T: Number`); compile-time parameters are checked against their declared type (`comptime n: Int`).

## 6. Generics and Comptime

Generics and comptime are independent language features.

Generics do not require comptime execution to work.

In particular:

- Generic type checking must work independently of comptime.
- Typespec constraints are resolved through ordinary static type checking.
- Comptime must not be required to establish ordinary generic type correctness.
- Comptime may eventually inspect or validate generic declarations.

Compile-time generic parameters are an explicit exception in the sense that their values must be available during compilation. This does not mean generic type checking itself depends on arbitrary comptime execution. (In the initial version a compile-time argument is a literal or the name of a function, never an arbitrary comptime computation.)

The separation should help keep the compiler architecture manageable. The keyword `comptime` in a generic parameter list and the `comptime fn` of the comptime system are related by name only.

## 7. Generic Instantiation

### 7.1 Monomorphization

Use monomorphization as the initial implementation strategy.

Monomorphization means generating a concrete implementation for each distinct combination of generic arguments that is actually used.

Example:

```lila
fn identity<T>(value: T) -> T {
    return value
}

let a: Int := identity(10)
let b: String := identity("hello")
```

The compiler effectively generates two implementations:

- `identity<Int>`
- `identity<String>`

Advantages:

- No runtime generic type information is necessary.
- No runtime dispatch overhead.
- The optimizer can specialize each implementation.
- Generic abstractions can achieve performance comparable to handwritten concrete implementations.

Potential disadvantages:

- Larger compiled binaries when many specializations are needed.
- Longer compilation times.
- Recursive generic instantiations require compiler safeguards.

Compile-time arguments are part of the instantiation key: the same function with different compile-time values or functions yields separate specializations (`sort<Int, ascending>` ≠ `sort<Int, descending>`).

### 7.2 Implementation requirements

Keep generic type checking separate from code generation.

The architecture should allow the compiler to evolve its instantiation strategy later without requiring a redesign of generic type checking.

The compiler must also detect or prevent infinite recursive generic instantiation. A recursion limit is enforced, and exceeding it is a compile-time error that names the offending instantiation.

## 8. Specialization

Arbitrary generic specialization is not supported initially.

A generic function should have one implementation for all types satisfying its constraints.

Example:

```lila
fn process<T>(value: T) {
    // General implementation
}
```

Developers cannot provide alternative implementations for particular generic arguments through a specialization mechanism.

Reasons for this restriction:

- Avoid complicated specialization resolution.
- Avoid overlapping specializations.
- Keep generic behavior predictable.
- Simplify compiler implementation.

If different behavior is needed, developers can use separate functions or explicit branching.

Specialization can be reconsidered in the future if concrete use cases justify it.

## 9. Type Inference

Initially, explicit types are required where necessary.

Basic generic type inference should be supported when relatively straightforward to implement.

### 9.1 Inferring type parameters

Example:

```lila
fn identity<T>(value: T) -> T {
    return value
}

let result := identity(42)
```

The compiler can infer that `T` is `Int`.

Multiple type parameters can also be inferred independently:

```lila
fn pair<A, B>(first: A, second: B) -> Pair<A, B> {
    ...
}

let result := pair(42, "hello")
```

The compiler can infer `A = Int` and `B = String`.

Initially, inference should be limited to:

- Inferring type parameters from function arguments.
- Inferring multiple type parameters independently.
- Using explicitly supplied type arguments when inference is insufficient.

Avoid complicated inference involving extensive constraint solving, return-type relationships, or deeply nested generic expressions.

Guiding principle:

Inference should make common generic calls convenient without turning the type checker into a complicated theorem prover.

More advanced inference can be introduced later.

(The implementation additionally uses the expected assignment type, e.g. `let b: Box<Int> := Box(42)`, and bounds such as `<E, C: Container<E>>`, as modest, already-existing inference sources. They remain deliberately simple.)

### 9.2 Compile-time parameters are never inferred

Type parameters may be inferred from value arguments. **Compile-time parameters cannot be inferred and must always be supplied explicitly.** Explicit arguments are written positionally in the angle brackets, in declaration order:

```lila
sort<Int, ascending>(numbers)   // OK: all arguments explicit
sort(numbers)                    // error: compile-time parameter 'compare' cannot be inferred
```

Rules:

- A generic call with **no** compile-time parameters may omit the argument list entirely (inference) or give all arguments.
- A generic call with compile-time parameters must give the **complete** list of generic arguments, types included, because the list is positional and the compile-time arguments come last.
- Partial explicit lists (some leading arguments given, the rest inferred) are not supported.

Rationale: a compile-time value or function selects an implementation and contributes to type identity (§5.4). Silently deriving it, or guessing it from context, would make it unclear which specialization the program uses. Requiring it explicitly keeps the chosen specialization visible at the call site. The all-or-none rule keeps the explicit argument syntax unambiguous and the inference algorithm free of partial-solution states, in line with the "no theorem prover" principle.

## 10. Generic Aliases

Generic aliases should be supported as a natural extension of LILA's existing alias feature.

Example:

```lila
alias PairOf<T> = Pair<T, T>
```

Generic aliases can also forward non-type compile-time parameters.

Example:

```lila
alias SmallBuffer<T> = FixedBuffer<T, 16>
alias Buffer<T, comptime N: Int> = FixedBuffer<T, N>
```

Requirements:

- Aliases can have type parameters.
- Aliases can have non-type compile-time parameters.
- Aliases can forward parameters to other generic types.
- Aliases do not introduce new types.
- Aliases do not introduce new runtime representations.

Aliases remain compile-time constructs with no runtime cost. `PairOf<Int>` and `Pair<Int, Int>` are the very same type, fully interchangeable.

Alias type parameters cannot carry typespec constraints. Constrain the aliased target type instead; the constraint is then checked when the alias is expanded.

A generic alias used without arguments is an error (`PairOf` alone is not a type), and circular generic aliases are rejected.

## 11. Conditional Conformance

Conditional conformance is a future feature, not an initial implementation requirement.

Conditional conformance allows a generic type to implement a typespec only when its generic parameters satisfy certain constraints.

Example (illustrative; the final syntax is open because `where` is now reserved for modules and must be reconsidered):

```lila
Array<T> implements Comparable
    where T: Comparable
```

This means `Array<T>` implements `Comparable` only when `T` itself implements `Comparable`.

For example:

- `Array<Int>` is comparable if `Int` is comparable.
- `Array<String>` is comparable if `String` is comparable.
- `Array<Person>` is comparable only if `Person` is comparable.

This allows generic types to derive capabilities from their contained types.

When conditional conformance is eventually introduced, overlapping conditional conformances should be prohibited.

The compiler should never have to choose between multiple competing implementations of the same typespec for the same concrete type.

Initially, generic types can implement typespecs unconditionally. Since external extensions no longer exist, any future conditional conformance must also be declared inside the type's own declaration.

## 12. Overloading

LILA currently does not support function overloading.

Consequently, generic overload resolution is outside the scope of this specification.

If function overloading is introduced later, its interaction with generic functions should be specified as part of that feature.

## 13. Future Possibilities

The following features are deliberately outside the initial scope:

- Arbitrary generic specialization.
- Conditional conformance.
- Advanced type inference.
- Generic functions as compile-time parameters.
- Functions with compile-time captures as generic arguments.
- Associated types.
- More advanced relationships between generic parameters.

These features should not be unnecessarily prevented by the initial architecture, but they are not implementation requirements. (Associated types already exist for typespecs in the current compiler; their deeper integration with generics remains future work.)

## 14. Guiding Principles

The generic system should follow these principles:

1. **Static type safety:** Generic correctness is established at compile time.
2. **Typespec-based constraints:** Use typespecs rather than introducing a separate constraint mechanism.
3. **Separation from comptime:** Generics do not depend on arbitrary compile-time execution.
4. **Performance:** Generic abstractions should not introduce unnecessary runtime overhead.
5. **Monomorphization:** Use concrete specializations as the initial implementation strategy.
6. **Simplicity:** Avoid complicated specialization and inference mechanisms unless there is a compelling reason.
7. **Extensibility:** The initial implementation should leave room for more advanced generic capabilities.

## 15. Implementation Priorities

| Feature | Priority |
|---|---|
| Generic functions | Foundational |
| Generic structs and objects | Foundational |
| Multiple type parameters | Foundational |
| Typespec constraints | Foundational |
| Generic type checking | Foundational |
| Explicit generic type arguments | Foundational |
| Monomorphization | Initial implementation strategy |
| Compile-time value parameters | Initial implementation |
| Compile-time function parameters | Important initial capability |
| Basic argument-based type inference | Initial or subsequent phase |
| Generic aliases | Subsequent phase |
| Generic typespecs | Subsequent phase |
| Conditional conformance | Future |
| Advanced inference | Future |
| Specialization | Not planned initially |

The implementation order can be adjusted according to compiler dependencies.

## 16. Decisions Made During Review

These three questions were asked while comparing the specification with the existing compiler, and answered by the language designer. They are recorded with their rationale.

1. **How is a compile-time function parameter typed?** — *With an explicit function type* (`comptime compare: (T, T) -> Bool`), checked against the named function passed in. Rejected alternative: inferring the signature from usage in the body. Reason: the signature must be the single source of truth, and generic bodies must be checkable at declaration (§5.3).
2. **Which compile-time value types are supported initially?** — *Integer types, `Bool`, and function types.* Rejected alternatives: integers and functions only (needlessly restrictive; `Bool` flags are a natural specialization switch), and any literal type including `Float` and `String` (floating-point and string identity/equality are awkward for type identity, §5.4).
3. **Can compile-time arguments be inferred, and can lists be partial?** — *No to both.* Type parameters may be inferred; compile-time parameters must be explicit; explicit lists are all-or-none (§9.2). Reason: visibility of the chosen specialization and a simple, predictable algorithm.
