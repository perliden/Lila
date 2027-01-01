# Typespecs & Generics

This document specifies LILA's compile-time-only typespec system: the unified built-in capability and numeric lattice, behavioral and marker typespecs, `sealed typespec`, complete type declarations, composition (`&`, `|`), effect-agnostic vs. explicit-contract requirements, `@lifetime` sub-contracting, generics, `<local? T>` locality polymorphism, and `comptime` generic parameters. For a concise overview, see [LANGUAGE_REFERENCE.md](../LANGUAGE_REFERENCE.md#10-typespecs--generics).

---

## 1. Core Principles

- **Zero runtime polymorphism:** Typespecs are strictly compile-time contracts. Generic code is checked parametrically at declaration time and monomorphized statically—no existential boxes, vtables, or dynamic dispatch.
- **Not value types:** Typespec names cannot be used as variable, field, parameter, or return types (`let x: Number := 1` is an error); use a constrained generic parameter (`fn f<T: Number>(x: T)`).
- **Complete type declarations:** Every user-defined type declares all fields, methods, operators, associated types, and `implements` conformances in a single declaration. There are no external extensions, retroactive conformances, or structural duck typing (structural `for..in` over `count()` + `get(Int)` is the sole legacy exception).

---

## 2. Built-In Capability & Numeric Typespec Lattice

LILA pre-defines nine **sealed**, compiler-derived typespecs:

```text
               NoDeinit
                  ▲
                  │
              Copyable        Escapable
                  ▲               ▲
                  └───────┬───────┘
                          │
                        Frozen
                          ▲
                          │
                        Number
                     ┌────┴────┐
                  Integer  FloatingPoint
                 ┌───┴───┐
            SignedInt UnsignedInt
```

### Exact Implication Edges

- `Copyable => NoDeinit`
- `Frozen => Escapable & Copyable & NoDeinit`
- `Number => Frozen & Equatable & Comparable & Hashable`
- `Integer => Number`
- `FloatingPoint => Number`
- `SignedInt => Integer`
- `UnsignedInt => Integer`

`Escapable` is strictly orthogonal to both `Copyable` and `NoDeinit`. Built-in sealed typespecs cannot be redefined or listed in a user `implements` clause, and erase completely during monomorphization.

### Membership Summary

| Typespec | Meaning & Membership |
| :--- | :--- |
| `Escapable` | `!isLocal(T)`: values that may outlive their declaring lexical scope. Implicitly required by every unannotated `<T>` and every associated type requirement. |
| `Copyable` | Values that may be copied implicitly without violating unique ownership, exclusivity, or `deinit` (`Copyable => NoDeinit`). Includes primitives, `String`, `Bool`, `view U`, `local Slice<T>`, `local SliceIter<T>`, `local StringSlice`, `multiple const ptr U`, `sync (const \| mut) ptr C`, `link U`, and plain/local closures. Composites (`struct`/`local struct`/`union`), containers, tuples, and unboxed closures derive `Copyable` structurally from fields/variants—so a struct/union containing only `Copyable` fields (including sync handles) is `Copyable` and copies by value (each handle refcount-incremented). Excludes `single (const \| mut) ptr`, `mut U`, `MutSlice<T>`, `MutSliceIter<T>`, `deinit` types, bare `isolated object` / `synchronized object`, `Invocation<R>`, `LiThreadHandle<R>`, and channel endpoints. |
| `NoDeinit` | Values that run no custom `deinit` or deterministic resource teardown on drop (decoupled from escapability). Includes primitives, `view U`, `mut U`, `Slice<T>`, `MutSlice<T>`, `SliceIter<T>`, `MutSliceIter<T>`, `StringSlice`, `multiple const ptr U`, `sync (const \| mut) ptr C`, and `link U`. `single (const \| mut) ptr U` satisfies `NoDeinit` iff `U: NoDeinit`. Composites containing only `NoDeinit` fields/variants (including sync handles) satisfy `NoDeinit`. Excludes `deinit` types (e.g., `Guard<view Int>`), `Invocation<R>`, `LiThreadHandle<R>`, and channel endpoints. |
| `Frozen` | Deeply immutable, copyable, escapable, thread-safe values (`Frozen => Escapable & Copyable & NoDeinit`). Permits primitives, `String`, `Bool`, `Range`/`ClosedRange`, `Array`/`FixedArray`/`Optional`/`Result`/tuples of `Frozen` (`Void` in `Result<Void, E>` acts as `Frozen`), `multiple const ptr U` (not closure pointers), non-ambient **unboxed** callables (named function items `__LilaFnItem_*` and unboxed closures `__LilaClosure_N` whose captured fields are all `Frozen` and whose body is `Pure` or `Contained`), and deeply immutable copyable value composites. **`Frozen` is structurally false whenever `containsSync(T)`**—no primitive/composite/container/tuple/unboxed closure holding a sync handle is `Frozen` (even if `Escapable & Copyable & NoDeinit`). Excludes erased function types (`(P...) -> R`, `single const ptr (P...) -> R`, `view (P...) -> R`), `single (const \| mut) ptr`, `link T`, `sync (const \| mut) ptr`, any containsSync composite/container/closure, local types, `isolated object`, `synchronized object`, `Invocation<R>`, `LiThreadHandle<R>`, channel endpoints, and ambient-effectful/non-`Frozen`-capturing closures. |
| `SignedInt` | `Int8 \| Int16 \| Int32 \| Int64` |
| `UnsignedInt` | `UInt8 \| UInt16 \| UInt32 \| UInt64` |
| `Integer` | `SignedInt \| UnsignedInt` |
| `FloatingPoint` | `Float32 \| Float64` |
| `Number` | `Integer \| FloatingPoint` |

Numeric category constraints also expose static constants on constrained type parameters: `T.zero`, `T.one`, `T.min`, `T.max`, and `T.bitWidth: Int` for any numeric-guaranteeing bound, plus `T.infinity` and `T.nan` when the bound guarantees `FloatingPoint` (`Number` alone does not). Composition follows capability intersection: `T: Number & FloatingPoint` exposes `T.infinity`, while `T: SignedInt | FloatingPoint` exposes only constants guaranteed by both branches. Specialization lowers these constants to concrete literals/monomorphization-aware numeric lowering.

### 2.1 The Built-In `Callable`, `CallableMut`, and `CallableOnce` Typespecs

`Callable`, `CallableMut`, and `CallableOnce` are sealed, compiler-derived behavioral typespecs (orthogonal to `Escapable`) that reuse LILA's function-signature grammar inside generic bounds, typespec intersection aliases, and associated type constraints. They form a strict subtype chain:

```text
Callable(P...) -> R   <:   CallableMut(P...) -> R   <:   CallableOnce(P...) -> R
```

```text
[@effects(...) | @banEffects(...)] (Callable | CallableMut | CallableOnce)(P1, P2, ...) -> R
```

```lila
typespec Mapper<In, Out> = @effects(Contained) Callable(take In) -> Out & Frozen

@effects(Pure)
fn applyTwice<T, F: @effects(Pure) Callable(T) -> T>(x: T, f: F) -> T = f(f(x))

@effects(Contained, Adapts)
fn runMut<T, local? F: CallableMut(T) -> T>(x: T, take f: F) -> T {
    var fm := take f
    return fm(fm(x))
}

@effects(Contained, Adapts)
fn runOnce<R, local? F: CallableOnce() -> R>(take f: F) -> R = (take f)()
```

- **Tier semantics:**
  - `Callable(P...) -> R`: callable repeatedly via `let` or `view F`; synthesizes `fn __call`.
  - `CallableMut(P...) -> R`: callable repeatedly via `var f` or `mut f`; synthesizes `mutating fn __call`; unconditionally `!Copyable` and `!Frozen`.
  - `CallableOnce(P...) -> R`: callable once via `(take f)(...)` or fresh rvalue; synthesizes `take fn __call`; unconditionally `!Copyable` and `!Frozen`.
- **Conforming concrete types:**
  - Named function items (`__LilaFnItem_*`), plain non-capturing function pointers `(P...) -> R`, and read-only unboxed closures satisfy all three tiers.
  - Mutable unboxed closures (`[var x]`, `[mut x]`, mutating `[take b]`) satisfy `CallableMut` and `CallableOnce`.
  - Consuming unboxed closures (taking/consuming a captured field) and unboxed `__LilaInvocation_N` structs satisfy `CallableOnce`.
  - `single const ptr [@effects(...)] Invocation<R>` satisfies `CallableOnce() -> R`.
  - `single const ptr [@effects(...)] (P...) -> R` and `view [@effects(...)] (P...) -> R` satisfy all three tiers (`!Frozen`; `single const ptr` is `!Copyable` & `!NoDeinit`).
- **Explicit return type required:** `-> R` is always required (including `-> Void`).
- **Valid positions & sealing:** Permitted in generic parameter bounds (`<F: ...>`, `<local? F: ...>`), `&` intersection aliases (any term may carry a leading `@effects(...)` or `@banEffects(...)` before `Callable*`), and associated type constraints. User declarations cannot write `implements Callable*(...) -> ...`, and `Callable*` is disallowed inside `|` typespec unions.
- **Conflicting intersections:** Intersecting two `Callable*` bounds with incompatible signatures is rejected at declaration time; intersecting same-signature bounds combines their effect contracts (`reqA ∩ reqB`) and takes the stricter tier (`Callable < CallableMut < CallableOnce`).
- **Locality & return constraint:** Unannotated `<F: Callable*(...)>` implicitly requires `F: Escapable`; `<local? F: Callable*(...)>` accepts both escapable and `!Escapable` callables. The return type `R` must satisfy `Escapable` (parameter slots `Pi` may be `!Escapable`).
- **Parameter modes, `Callable*(take P)` & `Callable*(view P)`:** Each slot accepts by-value `T`, `take T`, `view T`, or `mut T` (positional-only; no labels or defaults). Declaring concrete `Callable(take Int) -> Int` is rejected at declaration time (matching Generalized `take`), and concrete `single (const | mut) ptr` parameters in `Callable*` bounds must write `take` (bare single-pointer parameters are declaration errors; use `view U` or `view (P...) -> R` to borrow). When a generic `P` in `Callable*(take P)` instantiates to a `Copyable` type, it accepts by-value `P` (and normalizes an explicit closure `take` parameter on copyable instantiations); when `P` instantiates to `!Copyable`, it requires `take P`, and untyped closure literals must write `fn (take x) = ...` in the closure header. For `Callable*(view P)`, a concrete by-value or auto-borrowed `P` (no `take`, no `mut`) satisfies the required `view P` slot when `P: Escapable` and `P` is not sync-bearing (`!containsSync(P)`, covering sync handles and any struct/local struct/union/container/closure holding them); passing a by-value `AppContext` to a required `view AppContext` slot is rejected. Matching is contravariant in parameters and covariant in return type.
- **Effect contracts:** Annotated `Callable*` bounds verify `concreteEffects ⊆ reqEffects` (plus purity when `Pure`). Unannotated `Callable*` bounds are **effect-agnostic**—calls to `f(...)` are deferred parametrically and verified at monomorphization against the caller's allowed effects, Pure-Read Conditions, global borrow locks, `synchronized object` ceilings, and `comptime`. Calling a monomorphized unboxed callable inside `@effects(Pure)` follows direct-call rules (a `@effects(Contained)` callable is permitted iff all mutated/taken arguments are purely function-local).
- **Bidirectional inference:** When calling a generic function with `f: F` where `F: [...] Callable*(P1, ..., Pn) -> R` and passing a closure literal (including via `|>`), type parameters already resolved from earlier arguments substitute into `P1, ..., Pn`, propagate into omitted closure parameter annotations, type-check the closure body (under the default non-`Globals` ceiling unless annotated), unify the inferred return type against `R`, verify `F`'s bounds, and bind `F := __LilaClosure_N`.

---

## 3. Built-In Behavioral Typespecs & Compiler-Registered Conformances

Three built-in behavioral typespecs cannot be redefined and may be implemented by user types. Their requirements are unannotated and therefore **effect-agnostic**:

| Built-In Typespec | Required Members |
| :--- | :--- |
| `Equatable` | `operator ==(a: Self, b: Self) -> Bool`, `operator !=(a: Self, b: Self) -> Bool = not (a == b)` |
| `Comparable` | `fn compare(other: Self) -> Int` |
| `Hashable` | `fn hash() -> UInt64` |

Built-in value types carry compiler-registered `@effects(Pure)` conformances (so `@effects(Pure)` generic callers like `min<T: Comparable>` succeed at monomorphization):

| Built-In Types | Compiler-Registered Conformances |
| :--- | :--- |
| `Int8`, `Int16`, `Int32`, `Int64` (`Int`) | `Equatable`, `Comparable`, `Hashable`, `SignedInt`, `Integer`, `Number` |
| `UInt8`, `UInt16`, `UInt32`, `UInt64` | `Equatable`, `Comparable`, `Hashable`, `UnsignedInt`, `Integer`, `Number` |
| `Float32`, `Float64` (`Float`) | `Equatable`, `Comparable`, `Hashable`, `FloatingPoint`, `Number` |
| `String`, `Bool` | `Equatable`, `Comparable`, `Hashable` |

Built-in value types expose `.compare(other: Self) -> Int` (returning `-1`, `0`, or `1`, with `false < true` for `Bool`) and `.hash() -> UInt64`. This central compiler registration is built-in only and is not available as a user extension mechanism.

The standard library additionally defines the behavioral typespec `std.string.Formattable` (re-exported by `std.prelude`):

```lila
typespec Formattable = object {
    fn format(out: mut StringBuilder)
}
```

Its requirement is unannotated and therefore effect-agnostic. Compiler-registered conformances exist for `Int8..Int64`, `UInt8..UInt64`, `Float32`, `Float64`, `Bool`, and `String`; `local StringSlice` declares `implements Formattable` in `std.string`. User `object`/`local object`/`isolated object`/`synchronized object`/`union` types may implement it, while `struct`/`newtype` have no methods and use structural formatting. For formatting dispatch, pointer/borrow types (`view`, `mut`, `single`, `multiple const`) forward `Formattable` conformance to their pointee (read-only auto-deref; single-pointer bindings stay `Live`); `sync` pointer forwarding is inherited from the existing general rule (non-mutating requirements only). Constrained `<local? T: Formattable>` calls adapt effects at monomorphization via `@effects(<Base>, Adapts)`, and unconstrained `<local? T>` formatting defers formatter/printability resolution to monomorphization.

---

## 4. Behavioral, Marker & Sealed Typespecs

### Behavioral Typespecs

```lila
typespec ValueContainer = object {
    type Element: Number
    fn first() -> Element
}

typespec Addable = object {
    operator +(a: Self, b: Self) -> Self
}
```

- Inside `= object { ... }`, `Self` denotes the conforming type.
- Allowed requirements: associated types (`type Name` or `type Name: Constraint`), `public` `let`/`var` fields (no `:=` defaults), `[mutating]` / `take` `fn` signatures (no `:=` default parameter values), `static let`/`static fn` signatures (`static` functions cannot be `mutating` or `take`), and `operator` signatures. `fn` / `mutating fn` / `take fn` / `static fn` requirements may declare trailing method type/`comptime` parameters (see **Generic Typespec Method Requirements (Tier 2)** below); `operator` requirements remain non-generic. `fn` / `mutating fn` / `take fn` / `static fn` / `operator` requirements may optionally carry a default implementation (see below). `private`, `isolated`, and `init` are forbidden.
- Static requirements are satisfied by matching `public` static members on objects and unions (a `static let` requirement requires a `static let`; a `static fn` requirement requires a static function with matching parameter modes/types, return covariance, lifetime contract, and explicit effect contract where present). Static functions follow free-function effect and ownership rules rather than inheriting the owner's receiver effects. Generic code dispatches through type-parameter qualification (`T.make(value: v)`, `T.tag`) and resolves to the concrete owner's static member during monomorphization:

  ```lila
  typespec Factory<T> = object {
      static fn make(value: T) -> Self
      static let tag: Int
      fn get() -> T
  }

  object Box<U> implements Factory<U> {
      public let value: U
      public static let tag: Int := 5
      public static fn make(n: U) -> Box<U> { return Box<U>(n) }
      public fn get() -> U { return self.value }
  }

  fn build<V, F: Factory<V>>(v: V) -> F = F.make(value: v)
  fn tagOf<F: Factory<Int>>() -> Int = F.tag
  ```
- **Conformance arity & requirement labels:** Conforming methods must match exact parameter arity (extra defaulted parameters do **not** satisfy a shorter requirement), though matching-arity conforming methods may declare defaults on requirement-matching parameters. Generic calls through a typespec-constrained type parameter (`fn run<P: Parser>(p: P)`) resolve argument labels against the **typespec requirement's** parameter names, while concrete calls resolve against the concrete method's parameter names and defaults.
- A `let` field requirement is satisfied by either `let` or `var`; a `var` requirement requires `var`.
- A `mutating fn` requirement is satisfied by either `mutating fn` or non-mutating `fn`; a non-mutating requirement requires a non-mutating `fn`.
- A consuming `take fn` requirement matches **exactly**: `take fn` must be implemented by `take fn`, and non-consuming `fn`/`mutating fn` requirements cannot be implemented by `take fn`.
- Generic `take` parameters (`fn f<T>(take x: T)`) allow `Copyable` call sites with or without `take` (copying, leaving the binding `Live`), require `take` or a fresh rvalue for `!Copyable` call sites, and normalize `(take T) -> R` to `(T) -> R` when `T` is monomorphized to a concrete `Copyable` type.
- All requirements must be satisfied by `public` members (`isolated` methods cannot satisfy typespec requirements).

### Generic Typespec Method Requirements (Tier 2)

Behavioral (and sealed) `typespec` declarations may declare generic `fn`, `mutating fn`, `take fn`, and `static fn` requirements:

```lila
typespec Sink<In> = object {
    @effects(Contained)
    mutating fn accept(take item: In) -> Bool
}

typespec Step<In, Out> = object {
    @effects(Contained)
    fn push<Down: Sink<Out>>(take item: In, down: mut Down) -> Bool
}

typespec BatchSource<Elem> = object {
    @effects(Contained)
    mutating fn drainBatch<S: Sink<Elem>, comptime BatchSize: Int>(sink: mut S) -> Bool
}

typespec Factory = object {
    static fn build<T: Formattable>(value: T) -> Self
}
```

- **Declaration rules:** Method generic parameters follow the method name and `TypeResolution`/parser rules for Tier 1: type parameters precede `comptime` parameters; `<local? U>` accepts no bound equal to or implying `Escapable`; explicit `view U`/`mut U` on a bare `<local? U>` is rejected; generic typespec requirements cannot declare default parameter values; method generic parameter names may not shadow the enclosing typespec's parameters, associated types, `Self`, or built-in type/typespec names; `operator` requirements cannot be generic. Later method type parameters may bound-reference earlier ones (`<T, S: Sink<T>>`), and method signatures/bounds may reference enclosing typespec parameters, `Self`, and `Self.Assoc`.
- **Exact alpha-equivalent conformance:** An implementing method satisfies a generic requirement iff, after substituting `Self`, enclosing typespec type arguments, and associated-type bindings, it matches:
  - receiver/static mode (`mutating fn` still accepts non-mutating `fn`; `take fn` and `static fn` match exactly);
  - generic parameter count/order/kind layout, `<local?>` polarity, and comptime parameter types;
  - canonical alpha-equivalent bounds after transparent alias expansion, `&`/`|` reordering, Callable effect normalization, and `Self`/enclosing substitution (renaming implementation parameters positionally to requirement parameters, including inside self-referential bounds);
  - value parameter types, ownership modes, return type, `@lifetime` sub-contracting, and explicit effect contracts (`implEffects ⊆ reqEffects`, including generic `take U` normalization to by-value when `U` is concretely `Copyable`).
  Contravariant bound-weakening is deferred: implementing `<T: Comparable>` as `<T>` or vice versa is rejected in v1. Type-kind invariants (synchronized monitor rules, `!Escapable` returns, `!Copyable` containsSync unions, etc.) continue to apply.
- **Composition & diamonds:** Same-name generic requirements in `A & B` must be alpha-equivalent (receiver/static mode, parameter lists/bounds, value/return signatures), otherwise the intersection is a declaration-time conflict; matching contracts combine as usual. A union bound `T: A | B` permits a generic method call only when both branches declare alpha-equivalent generic requirements (effect-agnostic if either is; otherwise unions combine contracts).
- **Constrained dispatch:** Calls through constrained type parameters (`s.push<...>(...)`, `T.build<...>(...)`) infer/bind method type arguments against the requirement signature (inference, explicit, and partial leading explicit arguments; comptime arguments must be explicit), validate bounds parametrically, resolve argument labels against requirement parameter names, and work through `|>` and `invocation`. After monomorphization the call resolves directly to the concrete specialized method/static function with zero vtables or runtime dispatch; recursive specialization uses the existing 32-level depth limit. Calling a constrained generic requirement method is Adapting Category (2) under `@effects(<Base>, Adapts)`; explicit requirement contracts are enforced parametrically and concrete Adapts specializations are additionally checked against explicit requirement contracts at each specialization.
- **Defaults:** Generic requirements may carry optional default bodies following Default Implementations below; default helpers carry the method's generic parameters and dispatch through the hidden generic helper with method type arguments forwarded at call sites.

### Default Implementations

A behavioral requirement may include a default implementation. The requirement remains part of the interface (generic lookup, `reflect`, and conformance see the same member); the default only supplies an implementation when the conforming type does not declare its own member.

```lila
typespec Equatable = object {
    operator ==(a: Self, b: Self) -> Bool
    operator !=(a: Self, b: Self) -> Bool = not (a == b)
}

typespec Contiguous<T> = object {
    @effects(Pure) fn count() -> Int
    @effects(Pure) fn isEmpty() -> Bool = self.count() == 0
}

typespec HasArea = object {
    let width: Int
    let height: Int
    @effects(Pure) fn area() -> Int = self.width * self.height
}

typespec Parseable = object {
    static fn parse(text: String) -> Optional<Self>
    static fn isValid(text: String) -> Bool = Self.parse(text).isSome()
}

struct Rect implements HasArea { width: Int; height: Int } // gains area()
newtype UserId = UInt64 implements Equatable             // built-in ==/!= satisfy Equatable
```

- **Syntax & v1 scope:** `fn`, `mutating fn`, `take fn`, `static fn`, and `operator` requirements accept either a block body `{ ... }` or an expression body `-> Ret = expr` (expression bodies require an explicit return type). Field requirements, `static let`, `init`, `deinit`, default parameter values, `private`/`isolated` modifiers, and method-level `where` clauses are not allowed on defaults in v1. Generic `fn` / `static fn` requirements with method type/`comptime` parameters may carry default bodies; calls infer/supply method type arguments and dispatch to the hidden generic default helper with those arguments.
- **Interface contract & annotations:** `@effects`/`@banEffects` and `@lifetime` on a defaulted requirement belong to the requirement, not just the body: every override and the inherited default must satisfy them, and generic callers may rely on them. An unannotated default is effect-agnostic at the interface; on a concrete implementor its effective effects are the union of the body's direct effects and the effects of requirements it calls (with `Pure` preserved only when all invoked requirements on the implementor are `Pure`/allowable local `Contained`). A default annotated `@effects(Pure)` may call an effect-agnostic requirement; implementors that inherit the default must then provide a sufficiently pure implementation, while an explicit override may avoid the call. Implementor header bounds and requirement contracts are checked even if the inherited default is never called.
- **Encapsulation & resolution:** A default body may access only `Self` members declared by its own typespec or refined parent typespecs—never private/isolated fields, `link T` internals, or implementor `where` types. Free functions, constants, and types in a default body resolve in the `typespec`'s declaring module (matching default parameter expressions), so private helpers of that module are usable and module opens at the implementor are irrelevant. `Self` must satisfy `Copyable` before a non-`take` `Self` value can be returned or copied; parameter ownership and `take` rules are those of ordinary generic code.
- **Overriding:** No `override` keyword is required. An explicit matching `public` member on the conforming type (in `fn`/`mutating fn`/`take fn`/`static fn`/`operator` form) replaces the inherited default and must satisfy normal conformance rules. Structs and newtypes inherit defaults but do not gain author-written methods in v1, so they cannot explicitly override; conflicts on them are resolved by a refining typespec.
- **Refinement & conflicts:** A refining typespec's own default supersedes an ancestor's default for conforming types. Re-declaring a member without a body keeps an inherited default while applying the refined contract. Shared-ancestor diamonds (`A = Base & X`, `B = Base & Y`, both inheriting `Base`'s default) are unambiguous. If two distinct default bodies are otherwise inherited for the same member/operator, the typespec composition remains a valid bound and every implementor must override the member or use a refining typespec that supplies a default. Textually identical bodies from different declarations still count as a conflict; provenance is by declaration. A member with the same name but an incompatible explicit signature is an ordinary conformance error.
- **Union typespecs:** Defaults participate under ordinary `A | B` rules: a member is callable through a union bound only if every branch supplies it, contracts merge as usual, and branch bodies are not themselves conflicts (the concrete implementor resolves its own member at monomorphization).
- **Type kinds:** `object`, `local object`, `isolated object`, `struct`, `union`, and `newtype` inherit defaults supported by their invariants. `newtype` defaults must be field-free; `mutating fn` defaults are unavailable to unions and newtypes. `synchronized object` defaults must avoid `take fn`, operators, `@lifetime`, non-`Escapable` returns, and effects outside the monitor ceiling, and execute inside the monitor lock. Built-in compiler-provided primitive/structural operators remain authoritative.
- **Recursion & reflection:** Default methods may call one another and recursively call themselves; an override is selected before the inherited body runs. There is no syntax to call a replaced parent default. `reflect.sideEffects(T.m)`, `reflect.params(T.m)`, and `reflect.returnType(T.m)` expose inherited defaults with the same logical signature as hand-written methods, and `comptime`/C-backend behavior follows ordinary generic specialization.
- **Strictness:** `@strictness` checks a default body once at its `typespec` declaration site. Inherited defaults do not produce `[missingEffects]`, `[missingDocumentation]`, or `[broadEffects]` against the implementing type.

### Marker Typespecs

A typespec with no `= ...` body defines a nominal marker:

```lila
typespec ThreadSafe
typespec Serializable
```

Two distinct marker typespecs are never equivalent, and conformance must be declared via `implements`.

### Sealed Typespecs

`sealed typespec` restricts which base types may declare `implements`:

```lila
sealed typespec KernelHandle for DeviceHandle, PipeHandle = object {
    fn close()
}
```

A `sealed typespec` with no `for` list permits no user conformances.

### Explicit Conformance & Uniqueness

- Duplicate conformances—including transitive duplicates (implementing both `Sequence` and `Container` when `Sequence = Container & Iterable`)—are compile-time errors.
- Diamond refinement (`A = Base & X`, `B = Base & Y`, implementing `A, B`) is allowed.
- A `newtype` has no body, so it cannot declare author-written methods; it may conform to marker typespecs, typespecs satisfied by built-in `==`/`!=` (such as `Equatable`), or typespecs whose requirements are all satisfied by inherited field-free defaults (the default body must not access instance fields). Structs likewise cannot declare methods but can inherit defaults, including `mutating fn` defaults on public fields. See **Default Implementations** above.

---

## 5. Composition (`&`, `|`) & Effect/Lifetime Contracts

`&` (intersection) binds tighter than `|` (union). Union typespecs (`A | B`) cannot appear in `implements`; types implement one constituent branch.

### Effect-Agnostic vs. Explicit-Contract Requirements

- **Unannotated requirement:** Effect-agnostic—no effect check occurs at `implements` time. Calls inside generic bodies are deferred parametrically and effect-checked at monomorphization against the concrete implementation (including enclosing `@effects`/`Pure` bounds, Pure-Read Conditions, mutable-global borrow locks, `synchronized object` ceilings, and `comptime`).
- **Explicit requirement (`@effects(...)` or `@banEffects(...)`):** Hard contract verified both at `implements` time (`implEffects ⊆ reqEffects`, plus `Pure` when required) and parametrically inside generic bodies. When a conforming method is declared `@effects(<Base>, Adapts)` and its concrete specialization exceeds the contract, the violation is reported lazily on first contract use; instantiating any generic declaration whose type-parameter bound requires that explicit contract with such a specialization is rejected immediately at instantiation.
- **Combination under `&`:** An explicit contract overrides an effect-agnostic requirement. Two explicit contracts intersect (`reqA ∩ reqB`, requiring `Pure` if either specifies `Pure`). Same-name generic method requirements must be alpha-equivalent on both branches; otherwise the intersection is rejected at declaration time.
- **Combination under `|`:** If either branch is effect-agnostic, the combined requirement is effect-agnostic. If both are explicit, allowed sets union (`reqA ∪ reqB`, `Pure` only if both are `Pure`). Generic method requirements are callable through a union bound only when every branch declares alpha-equivalent generic signatures.

### `@lifetime` Sub-Contracting

- `@lifetime(immortal)` satisfies any requirement.
- `@lifetime(copy self)` satisfies `@lifetime(self)` and `@lifetime(mut self)`.
- `@lifetime(self)` satisfies `@lifetime(mut self)` when the return type contains no mutable local borrows.

---

## 6. Generics, `<local? T>` & `comptime` Parameters

### Type Inference & Parametric Checking

- Functions, `struct`s, `object`s, `union`s, `typespec`s, and parameterized `alias`es may declare `<T, U: Constraint>`.
- Type arguments may be passed explicitly (`f<Int32>(x)`) or inferred from arguments, expected return/assignment types, and constrained parameters (`<E, C: IndexedContainer<E>>`).
- Inside generic bodies constrained only by `T: Number`, untyped literals default to `Int64`/`Float64` and unary `-` is rejected (because `Number` includes unsigned integers). Constrain by `SignedInt` or `FloatingPoint` for generic negation.
- Generic `object`s with `isolated` fields of unconstrained `T` are validated provisionally at declaration time and finalized at monomorphization; similarly, reachable `sync (const | mut) ptr` behind generic `single const ptr T` and any `containsSync` stored via generic substitution are checked at monomorphization. `struct`/`local struct`/`union` generic instantiations allow substituted fields/variants eventually containing sync (least-fixed-point structural `containsSync` over concrete substituted field types, cycle-safe; phantom type arguments that do not occur in stored fields do not make a value containsSync), whereas generic `object`/`local object`/`isolated object`/`synchronized object` fields, stdlib object collections (`Deque`/`Map`/`Set`), and `newtype` underlying types (direct, via alias, or via generic instantiation) reject containsSync substitutions at monomorphization. Alias resolution is transparent and never hides sync fields.

### Generic Instance Methods (Tier 1)

In addition to generic declarations (`object`, `union`, `struct`, generic `fn`), instance methods on `object`/`local object`/`isolated object`/`synchronized object` and `union` declarations may declare trailing method type/comptime parameters after the method name: `fn map<U>(f: ...) -> ...`, `mutating fn add<U>(...)`, `take fn consume<U>(...)`, `fn repeat<comptime N: Int>(...)`. Method parameters cannot shadow enclosing/owner type parameters, associated types, `Self`, or built-in type names. Full rules, call syntax, monomorphization, receiver modes, `invocation`, reflection, and interactions with `Adapts`/`@lifetime`/sync/isolated/`containsSync` live in [GENERIC_METHODS.md](GENERIC_METHODS.md).

- Allowed: object/local/isolated/synchronized instance `fn`, `mutating fn`, `take fn` (union `fn`/`take fn`); generic and non-generic owners; local types; method-level `where` helpers; `comptime` control flow; inference, explicit and partial leading explicit type args, pipes, and invocation targets; static generic methods with explicit method args (`Type.method<T>`, `Owner<Args>.method<T>`); reflection on templates.
- Forbidden: generic `fn init`, `deinit`, custom `operator`, and generic `operator` requirements in typespecs; first-class bound generic method values. Generic behavioral/sealed typespec method requirements and default implementations are specified in **Generic Typespec Method Requirements (Tier 2)** above.

```lila
object Box<T> {
    public let value: T
    public fn init(value: T) { self.value := value }
    @effects(Pure)
    public fn map<U>(f: @effects(Pure) (T) -> U) -> Box<U> = Box<U>(f(self.value))
}
union Maybe<T> = | Some(value: T) | None {
    public fn map<U>(f: @effects(Pure) (T) -> U) -> Maybe<U> {
        match self {
            Some(x) => return Some<U>(f(x))
            None => return None
        }
    }
}
```

### Locality-Polymorphic Generics (`<local? T>`)

- Every unannotated `<T>` implicitly carries `T: Escapable`.
- `<local? T>` (placed before any `comptime` parameters) suppresses implicit `Escapable`, accepting both escapable and `!Escapable` types (`view U`, `mut U`, local composites, `view (...) -> R` closures, and conditionally local types).
- **Valid bounds:** `NoDeinit`, `Copyable`, and marker/behavioral typespecs that do not imply `Escapable`.
- **Rejected bounds:** Any bound equal to or transitively implying `Escapable` (`Escapable`, `Frozen`, `Number`, `Integer`, `SignedInt`, `UnsignedInt`, `FloatingPoint`, or user refinements of `Escapable`) is a declaration-time error instructing to remove `local?`.
- **Recursion ban & fixed-point classification:** Any union participating in a direct or mutual recursion cycle cannot declare `<local? T>` or hold local payloads—all local unions remain stack-allocated. Across direct or mutual recursion cycles, `Copyable`, `NoDeinit`, and `Frozen` follow greatest-fixed-point semantics: a cycle satisfies the capability unless some member in the cycle transitively violates it (independent of query order).
- **Restrictions:** Explicit `view T`/`mut T` on a bare `<local? T>` parameter is rejected; wrapping a conditionally local composite (`view Optional<T>`) remains valid. The sync lift applies structurally to `struct`, `local struct`, and `union` (concrete, `<T>`, `<local? T>`, and recursive unions remain `Escapable`-only), **not** to objects: `object`/`local object`/`isolated object`/`synchronized object` fields and `newtype` underlying types still reject `sync (const | mut) ptr` and any containsSync substitution. A `<local? T>` struct/union may store sync handles and remain conditionally local; `view T`/`mut T` on it stays rejected because `containsSync` is unborrowable.
- **Reborrowing & storage:** Passing a borrow-only mutable local (`mut U`, `local MutSlice<U>`) to a `<local? T>` value parameter or constructor (`Some(elem)`, `pick(m1, m2, flag)`) requires no call-site `mut` and holds an Exclusive `cursorLock`. Conditionally local types use inline stack-compatible storage, run `deinit` before releasing borrow locks, and allow `var` bindings on structs/unions (`var opt: Optional<view Int> := None`).

### Adaptive Generic Effects (`@effects(<Base>, Adapts)`)

Generic functions/methods that wrap effect-agnostic `Callable` bounds or behavioral typespec requirements (including `Formattable.format`, used by `fmt"..."`, `std.string.toString`, and `std.io.{print, println, ...}`) can state the exact base effects of their own body and propagate the concrete effects of adapting operations to callers at monomorphization:

```lila
@effects(Pure, Adapts)
fn min<T: Comparable>(a: T, b: T) -> T {
    if a.compare(b) <= 0 { return a }
    return b
}

@effects(Contained, Adapts)
fn countItems<T, I: Iterator<T>>(it: mut I) -> Int {
    var n := 0
    for _ in it { n := n + 1 }
    return n
}

object BoxedKey<T: Comparable> implements Comparable {
    public let key: T
    @effects(Pure, Adapts)
    public fn compare(other: BoxedKey<T>) -> Int = self.key.compare(other.key)
}
```

* **Positions & genericity:** Allowed on generic top-level/nested `fn`, generic `where` helpers declaring their own type parameter, and methods/`fn init`/operators on generic `object`/`local object`/`isolated object`/`union`. Rejected on non-generic declarations, `fn main()`, `deinit`, `comptime fn`, `synchronized object` members, type headers, typespec requirements/`Callable` bounds/function types, and closures. `Adapts` is a contextual token only inside `@effects(...)`/`@banEffects(...)` (inside `@banEffects` it is an `invalidAnnotation` error; bare `@effects(Adapts)` and combining `Pure`/`Contained` with ambient effects alongside `Adapts` are `invalidAnnotation` errors).
* **Deferred operations only:** Declaration-time checking enforces ownership/borrow/Pure structural rules and all non-deferred effects against `<Base>`. Only effect-allowance checking defers for the four adapting categories: generic `Callable` invocations (and callback intrinsics such as `__pipeCallSinkGuarded<T,F>`), behavioral typespec method/operator dispatches (including Tier 2 generic method requirements), nested Adapts calls with open type arguments, and T-dependent generic drop deinit effects. Concrete called Adapts specializations (all type arguments concrete) are ordinary concrete operations; generic method specializations that are Adapts are checked against explicit requirement contracts when instantiated.
* **Where helpers & nested fns:** Unannotated `where` helpers and unannotated nested non-generic functions inside an Adapts declaration inherit `<Base>` without `Adapts`; generic `where` helpers may explicitly opt into `<Base> ⊆ enclosingBound`. Generic object/union methods with `Adapts` must satisfy the header bound at declaration; concrete specialization header violations fail lazily on first member use (`[methodExceedsObjectEffects]`), not when merely naming/constructing the generic type. Generic wrapper `Box<T>.deinit` keeps its explicit body check under its own fixed bound while structural `T` field teardown propagates `effectiveDeinitEffects(T)` at drop sites (with shallow `reflect.deinitSideEffects` reporting only direct effects).
* **Summary & callers:** Each specialization computes `effectiveEffects`/`isPure`, signature-conservative mutation indices/self mutation plus actual body mutation sets, and effect origins. `Pure` callers allow `Pure` specializations, or `Contained` specializations whose mutated/taken targets map to caller-local roots (matching existing direct-`Contained` local-target rules). Pure-Read Conditions reject specializations with actual mutated parameters/self. No new Pure sync/channel restriction is introduced. `pure-deinit` reuses existing rules verbatim.
* **Closures/defaults:** Closure literal bodies inherit the enclosing Adapts deferral context (constructing/returning does not widen; invoking contributes concrete `__call` effects). Adapting operations in omitted default expressions are excluded from callee summaries/stamped function-item effects and checked against the caller only when omitted.
* **Function items, invocations, reflection:** Instantiated Adapts function items carry specialized effects and derive `Frozen` from them (`min<Int>` Frozen, `min<LoggingId>` with `IO.Console` not Frozen). `invocation f<T>(...)` stamps specialization effects immediately. `reflect.sideEffects`/`hasSideEffect`/`isPure` report specialized/stamped effects on function-item `ReflectType`s and `Invocation<R>` targets; `reflect.annotations` continues to report `"effects"` only.

### Compile-Time Generic Parameters (`comptime`)

Generic parameter lists may declare compile-time values (`comptime N: Int`, `String`, `Bool`, fixed-width integers) and compile-time non-generic function references (`comptime cmp: (T, T) -> Bool`). `comptime` parameters must follow all type parameters, cannot be inferred from value arguments, and must be supplied explicitly.
