# Declaration-Associated Modules (`where`)

A `where` clause attaches a private, compile-time local module directly to the immediately preceding declaration, keeping helper logic and private internal types scoped to their owner without polluting enclosing module namespaces.

---

## 1. Supported Owners & Syntax

A `where` clause may attach to:

- `fn` and `comptime fn`
- `object`, `local object`, `isolated object`, `synchronized object`
- Object `init`, `deinit`, methods, and custom operators
- **`union` methods and `union` operators** (not `union` type declarations themselves)
- Individual statements (**statement-level `where`**, supporting `fn` closures/helpers in v1; see [CLOSURES.md](CLOSURES.md))

Two surface forms are supported (at most one `where` clause per owner):

1. **Braced:** `where { ... }` — the opening `{` must appear on the **same line** as `where`.
2. **Braceless single-declaration:** `where <decl>`.

```lila
fn formatRange(lo: Int, hi: Int) -> String {
    return bracket(clamp(lo, hi))
} where {
    let minAllowed := 0
    fn clamp(a, b) {
        if a < minAllowed { return minAllowed }
        if a > b { return b }
        return a
    }
    fn bracket(v: Int) -> String = "[" ++ std.convert.intToString(v) ++ "]"
}
```

---

## 2. Permitted & Forbidden Items Inside `where`

- **Permitted:** `fn`, `comptime fn`, compile-time `let` constants, `struct`, `union`, `object`, `local struct`, `local object`, `newtype`, `alias`, `typespec` / `sealed typespec`, `comptime { ... }`, and non-`public` `open` directives.
- **Forbidden:** Mutable `var` declarations, destructuring `let` declarations, visibility modifiers (`public`, `private`, `fileprivate`, `isolated`), `@strictness(...)`, nested `module` declarations, and executable statements directly inside `where`.

### Compile-Time `let` Constants

`let` bindings inside `where` are evaluated at **compile time** under `comptime` rules (effect-free/compile-time expressions only; calling runtime functions with ambient effects such as `Outside`, `Concurrency`, `Blocking`, or `Globals` is a compile-time error).

---

## 3. No Capture, Privacy & Collisions

- `where` items never capture enclosing parameters, local variables, `self`, or enclosing object type/comptime parameters.
- Declarations inside `where` are invisible outside their enclosing owner.
- Shadowing an outer declaration emits a compile-time warning.
- Colliding with the enclosing declaration's name, its parameters/fields/methods, or a visible module name is a compile-time error.

---

## 4. Type Inference & Effect Inheritance

- Non-generic `where` helpers on callables may omit parameter types and return types when unambiguously determinable by monomorphic inference.
- When an untyped non-`take` `where` helper parameter is called with a `single (const | mut) ptr U` (addressable or fresh rvalue) and `view U` is valid, inference normalizes the parameter to `view U` and unifies `single ptr U`, `U`, and `view U` call sites; unborrowable pointees (containsSync/sync-bearing, `Invocation<R>`, erased-closure pointers)—including `single mut ptr AppContext`—fail with a hint to annotate the parameter explicitly (for example with `take x`). Bare `!Copyable` composite call sites infer the composite type and auto-borrow read-only, **except** containsSync structs/unions: an untyped non-`take` helper called with a Copyable containsSync struct/union infers a **value-copy** parameter (never `view`), and with a `!Copyable` containsSync value rejects and directs annotating `take x: ...`. Explicit untyped `take x` parameters preserve ownership and infer the source type (for Copyable types this normalizes to a copy at monomorphization; for `!Copyable` it consumes).
- Typed `where` helper parameters (`x: Int := 0`) may declare default parameter values and accept labeled arguments; untyped inferred `where` parameters (`fn clamp(a, b)`) forbid defaults.
- **Scoping of default expressions:** `where` helpers see sibling `where` items and outer module scope. A function's header parameter defaults do **not** see its own trailing `where` block. Object `where` items are in scope only for `isolated` method defaults (not `public`, `private`, or `init`).
- `where` items inherit the enclosing declaration's effective effect bound (they may explicitly narrow via `@effects(...)`, never widen).
- `where` helpers are exempt from `[missingEffects]` under `moderate` and `laborious` and inherit the enclosing declaration's `@strictness(...)` level.

---

## 5. Object-Level `where` Clauses

- Types and aliases declared in an object's `where` block may be used in:
  - `isolated` fields (all object kinds)
  - `private` fields (`object` / `local object`)
  - `init`, `deinit`, method, and operator bodies
  - `isolated` method signatures (including `@lifetime(...)` borrows on non-synchronized objects)
- They are **strictly forbidden** outside the object, in `public` fields, in `type Assoc = ...` bindings, and in `public`, `private`, `init`, and `operator` signatures.
- **Inside `isolated object`:**
  - `where` type definitions (`struct`, `union`, `alias`) may contain `link T` (`multiple mut ptr T`).
  - `where` free functions cannot accept or return `link T`, **but can accept `view Node` and `mut Node`** (callable from `mutating fn` with `helper(mut linkVar)`).
  - Non-isolated `where` clauses forbid `link T` everywhere.
- **Explicit `fn init` requirement:** Any object with a field referencing a `where`-declared type or `link T` **must** declare an explicit `fn init` (even if all fields have defaults), preventing an auto-generated public constructor from leaking internal types.
- Object `where` items are checked once and do not duplicate symbols across generic monomorphizations.
