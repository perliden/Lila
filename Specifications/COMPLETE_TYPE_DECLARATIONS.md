# Complete Type Declarations

**Normative Language Specification**

This document specifies LILA's Complete Type Declarations model, explicit `implements` conformance rules, the prohibition on external extensions, built-in typespecs and built-in type conformances, the restriction of `sealed` to typespecs, and the relationship between complete type declarations and isolation support.

---

## 1. Principle

Every user-defined type in LILA (`object`, `synchronized object`, `struct`, `union`, and `newtype`) must have its complete definition in one place. Its declaration defines the entire implementation and all the capabilities it provides.

This includes:

- All fields and stored properties.
- All methods.
- All operators.
- All associated types.
- All typespec conformances.
- All other declarations that form part of the type's definition.

A type's declaration is therefore the authoritative and complete description of that type.

The language does not support external extensions, retroactive conformances, or other mechanisms for adding functionality to an existing type from elsewhere.

This is a fundamental language-design principle, not merely a stylistic convention.

---

## 2. Typespec Conformances

Typespec conformances must be declared directly in the type declaration using `implements`. LILA does not support implicit structural duck typing or post-hoc retroactive conformance declarations.

For example:

```lila
typespec Comparable = object {
    fn compare(other: Self) -> Int
}

typespec Hashable = object {
    fn hash() -> UInt64
}

object UserId implements Comparable, Hashable {
    public let value: UInt64

    public fn compare(other: UserId) -> Int {
        if self.value < other.value { return -1 }
        if self.value > other.value { return 1 }
        return 0
    }

    public fn hash() -> UInt64 {
        return self.value
    }
}
```

The type must provide all the functionality required by its typespecs within its own declaration. Inside `object` and `synchronized object` declarations, members default to `private`, so members that satisfy typespec requirements are declared `public`.

A separate declaration elsewhere cannot:

- Add a typespec conformance.
- Supply missing methods required by a typespec.
- Add associated types required by a typespec.
- Override or replace an existing implementation.

The compiler verifies that every declared conformance is satisfied by the type's implementation. In addition, conformance declarations must be unique: a type cannot declare the same typespec conformance more than once directly, nor through duplicate inheritance paths unless those paths share a common diamond refinement ancestor.

This ensures that inspecting a type declaration reveals exactly which typespecs it conforms to and how it implements them.

---

## 3. No External Extensions and Removal of `sealed` on Types

LILA does not provide extension methods or external type extensions. There is no `extend` declaration or equivalent external extension mechanism in the language.

In particular, there is no mechanism for another module or source file to:

- Add methods to an existing type.
- Add or override operators.
- Add fields or stored properties.
- Add associated types.
- Add typespec conformances.
- Change or replace existing implementations.

Importing or opening another module (via `open`) must never silently change the capabilities or behavior of a type.

A type's implementation remains fixed by its own declaration.

This is intentional. LILA favors explicit and discoverable type definitions over the flexibility of distributing a type's implementation across multiple files or modules.

### Removal of `sealed` on User-Defined Types

Because every user-defined type is already complete and closed against external extensions by construction, applying a `sealed` modifier directly to `object`, `struct`, `union`, or `newtype` declarations is redundant and is rejected at parse time.

The `sealed` keyword is reserved exclusively for `sealed typespec` declarations, where it restricts which types may conform to a behavioral or structural contract (either via an explicit `for TypeA, TypeB` allow-list, or a closed set when `for` is omitted):

```lila
sealed typespec KernelHandle for DeviceHandle, PipeHandle = object {
    fn close()
}
```

---

## 4. Built-in Types and Built-in Typespecs

Built-in types are a special case.

Some built-in functionality is implemented directly by the compiler or runtime rather than expressed as ordinary LILA source code. Consequently, their methods and typespec conformances are documented and registered centrally as part of the language's built-in definitions.

### Built-in Typespecs

LILA provides two groups of built-in typespecs:

1. **Sealed numeric category typespecs** (`isSealed: true`):

| Built-In Typespec | Meaning / Membership |
|---|---|
| `SignedInt` | `Int8 \| Int16 \| Int32 \| Int64` |
| `UnsignedInt` | `UInt8 \| UInt16 \| UInt32 \| UInt64` |
| `Integer` | `SignedInt \| UnsignedInt` |
| `FloatingPoint` | `Float32 \| Float64` |
| `Number` | `Integer \| FloatingPoint` |

2. **Unsealed behavioral typespecs**:

| Built-In Typespec | Required Members |
|---|---|
| `Equatable` | `operator ==(a: Self, b: Self) -> Bool`, `operator !=(a: Self, b: Self) -> Bool` |
| `Comparable` | `fn compare(other: Self) -> Int` |
| `Hashable` | `fn hash() -> UInt64` |

User code cannot redefine these built-in typespecs. User-defined types may conform to `Equatable`, `Comparable`, and `Hashable` inline in their own `implements` clause by providing the required `public` members.

### Compiler-Registered Built-in Conformances

Built-in value types carry compiler-registered conformances to the built-in typespecs:

| Built-In Types | Compiler-Registered Conformances |
|---|---|
| `Int8`, `Int16`, `Int32`, `Int64` (`Int`) | `Equatable`, `Comparable`, `Hashable`, `SignedInt`, `Integer`, `Number` |
| `UInt8`, `UInt16`, `UInt32`, `UInt64` | `Equatable`, `Comparable`, `Hashable`, `UnsignedInt`, `Integer`, `Number` |
| `Float32`, `Float64` (`Float`) | `Equatable`, `Comparable`, `Hashable`, `FloatingPoint`, `Number` |
| `String`, `Bool` | `Equatable`, `Comparable`, `Hashable` |

Transitively, constraints on `SignedInt`, `UnsignedInt`, `Integer`, `FloatingPoint`, or `Number` satisfy `Equatable`, `Comparable`, and `Hashable` for built-in numeric types.

Built-in `.compare(other: Self) -> Int` and `.hash() -> UInt64` implementations are deterministic and evaluate identically at compile time and at runtime in `LilaVM`:

- For `Bool`, `false` orders before `true` (`false < true`).
- Built-in `.hash()` produces a deterministic 64-bit FNV-1a hash; for floating-point values, `-0.0` is normalized to `+0.0` so equal zero values hash identically.
- For `struct` and `union` types, `Equatable` conformance relies on built-in structural equality (`==` / `!=`), which is available unless the type contains function-typed fields.
- A `newtype` wrapping a built-in type supports structural equality (`Equatable`) when the underlying type is equatable, and does **not** automatically inherit `Comparable`, `Hashable`, or methods from its wrapped type—any conformances or methods on a `newtype` must be declared explicitly on the `newtype` itself.

> [!NOTE]
> These centrally documented definitions are part of LILA itself, not an extension mechanism available to ordinary user code. This exception must not be generalized to user-defined types.

---

## 5. Relationship to Isolation Support

Complete type declarations provide a sound architectural foundation for LILA's isolation and concurrency model.

LILA supports `isolated` fields inside `object` declarations as well as `synchronized object` declarations (see [SYNCHRONIZED_OBJECTS.md](SYNCHRONIZED_OBJECTS.md)), requiring the compiler to reason about how a type's methods interact with its isolated fields and whether its isolation boundaries are respected.

Allowing methods to be added externally would complicate this analysis. The compiler would need to discover and analyze methods distributed across potentially unrelated files and modules. It would also need to ensure that externally added methods cannot undermine isolation guarantees established when analyzing the original type.

By requiring all methods to be declared alongside their type, LILA establishes a clear boundary for isolation analysis. Because every method and operator belonging to a user-defined type is declared together inside the type itself, the compiler can identify the complete set of methods belonging to a type and examine their interactions with its isolated state.

This does not mean that isolation analysis only needs to consider the type declaration. Interactions between different types still require appropriate analysis. However, the complete-type principle ensures that the implementation of a particular type cannot be silently expanded from elsewhere.

This principle was established as a foundational architectural rule ahead of concurrency and isolation support, and LILA's `isolated` fields and `synchronized object` rules now build directly on that complete-type boundary.

---

## 6. Design Rationale

This principle supports several broader goals of LILA:

- **Locality:** Everything belonging to a type can be found in its declaration.
- **Discoverability:** Its methods, operators, and typespec conformances are immediately visible.
- **Predictability:** Importing or opening another module cannot change the definition or capabilities of an existing type.
- **Maintainability:** Developers do not need to search an entire codebase for external additions to a type.
- **Compiler simplicity:** Type checking can operate on a complete, well-defined set of type members.
- **Isolation and concurrency safety:** The principle provides a simpler and more reliable foundation for implementing and enforcing isolation analysis.
- **Explicitness:** A type's author explicitly defines the complete contract that the type provides.

---

## 7. Summary Rule

**Every user-defined type is defined completely in one place. Its fields, methods, operators, associated types, and typespec conformances are all declared together. No external declaration may extend the type or add functionality or conformances to it. Built-in types are the only exception in how their compiler-provided implementations and conformances are represented and documented.**

This is a fundamental language-design principle. It applies across all of LILA independently of whether a given type uses `isolated` state or concurrency features.
