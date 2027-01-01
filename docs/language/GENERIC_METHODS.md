# Generic Instance Methods (Tier 1)

This document specifies LILA's compile-time generic instance methods on `object`, `local object`, `isolated object`, `synchronized object`, and `union` declarations. For the base generics/typespec model, see [TYPESPECS_AND_GENERICS.md](TYPESPECS_AND_GENERICS.md); for concise syntax, see [LANGUAGE_REFERENCE.md](../LANGUAGE_REFERENCE.md#10-typespecs--generics).

---

## 1. Syntax & Declarations

A non-static method may declare type and `comptime` parameters after its name, before its parameter list:

```lila
object Box<T> {
    public let value: T

    @effects(Pure)
    public fn init(value: T) { self.value := value }

    // Type parameter, with optional constraint
    @effects(Pure)
    public fn map<U>(f: @effects(Pure) (T) -> U) -> Box<U> {
        return Box<U>(value: f(self.value))
    }

    // Multiple parameters and bounded method parameters
    @effects(Pure)
    public fn firstOr<A, B: Equatable>(a: A, b: B, fallback: A) -> A {
        if a == fallback { return a }
        return a
    }

    // Compile-time parameters (placed after all type parameters)
    public fn repeat<comptime N: Int>(x: Int) -> Int {
        return x + N
    }
}
```

Allowed on all `fn`, `mutating fn`, and `take fn` instance methods of objects (including local, isolated, and synchronized objects) and unions (`fn`/`take fn` only, matching union constraints). Generic methods may be declared on both generic and non-generic owners, and local type declarations inside functions, and may declare trailing `where { ... }` helper modules.

Forbidden forms:

- Generic `fn init` (`'init' cannot declare generic type parameters` parse error).
- Generic `deinit` (`'deinit' cannot declare generic type parameters` parse error).
- Generic custom `operator` declarations (`custom operators cannot declare generic type parameters` parse error).
- Method type parameters that shadow an enclosing/owner type parameter, associated type, `Self`, or built-in type name (`duplicateTypeParameter`).
- First-class bound generic method values. A generic method can only be called directly; use a closure or a generic helper if you need a callable value.

---

## 2. Calling Generic Methods

### Inference & Explicit Type Arguments

Method type arguments are inferred from explicit argument expressions, expected return types, owner type arguments, and `Callable` bounds, or supplied explicitly after the method name:

```lila
let b := Box<Int>(value: 4)

// Inferred from the closure/return context
let mapped := b.map(fn (x: Int) -> String = "value: \(x)")

// Explicit method type arguments
let mapped2 := b.map<String>(fn (x: Int) -> String = "ok")

// Partial leading explicit arguments: remaining method parameters are inferred
let partial := b.firstPair<String, Int>("a", 1) // both explicit
let partial2 := b.firstPair<String>("a", 1)    // A explicit, B inferred
```

`comptime` method parameters cannot be inferred and must be supplied explicitly:

```lila
let x := b.repeat<3>(10) // 13
```

When a method type parameter is not determined by any argument, expected return type, or owner substitution, the compiler reports `cannotInferTypeArgument(param:target:)`; `comptime` parameters report `comptimeArgumentRequired`.

### Pipe Forward (`|>`)

Generic methods work with the `|>` operator exactly like non-generic methods; the piped value becomes the first argument:

```lila
let out := 5 |> Inc(base: 10).plus<Int>()
```

### Default Arguments & Labels

Existing labeled/default parameter rules apply to generic methods. Defaults are substituted using the inferred/resolved method type arguments, and omitted defaults are evaluated at the call site.

### Receiver Auto-Deref & Receiver Modes

Calls resolve through the existing receiver auto-deref rules for `view T`, `mut T`, `single const ptr T`, `single mut ptr T`, `multiple const ptr T`, `link T`, and `synchronized` receivers:

- Read-only generic methods accept immutable/value/borrow/pointer receivers.
- `mutating fn` generic methods require a mutable receiver (mutable lvalue or mutable pointer); calling on a `view`/`const` borrow is rejected.
- `take fn` generic methods consume the receiver per existing consuming-method rules (`(take receiver).method<...>(...)`), and direct calls on `mut`/`view` borrows are rejected.
- Synchronized-object generic methods acquire the monitor lock like ordinary synchronized methods; generic methods cannot be `take fn` or `@effects(Pure)` on a synchronized object.
- Isolated-object generic methods follow isolated field/object access and `link T` confinement rules.

### Invocation Targets

A generic method call can be the target of a deferred `invocation`:

```lila
let job := invocation worker.process<Int>(42)
let result := execute(take job)
```

- Receiver and arguments evaluate eagerly at invocation construction.
- Read-only receivers are captured by value (or local view borrow for non-copyable addressable receivers); mutating receivers capture a mutable borrow; consuming receivers transfer ownership. Captured local borrows make the invocation local (`!Escapable`) and enforce borrow locks until it is consumed/dropped.
- Target effects (including computed `@effects(<Base>, Adapts)` summaries) are stamped on the invocation's `CallableOnce() -> R` type; constructing an invocation does not charge target effects to the caller. Executing/boxing checks them against the caller/ceiling.
- `isolated` fields, standalone `link T`, and local return types are rejected in invocation captures, matching ordinary invocation rules.
- Static generic methods may also be called through their normal `Type.method<...>` syntax; `invocation Type.method<...>(...)` is not supported as a generic-method target in Tier 1 (invoke a free function or an instance method instead).

---

## 3. Semantics & Monomorphization

Generic methods are templates stored on their owning object/union and are never lowered as runtime generic functions. At a call site:

1. Method type parameters are inferred/bound (using owner type arguments when the receiver is generic).
2. If the receiver type and all method type arguments are concrete, the method body is instantiated and checked for that specialization, and emitted under an internal specialized method name (`method__mono<...>`), injected into the owning type declaration.
3. Inside an enclosing generic body, an unresolved generic method call remains a symbolic generic method call and is specialized when the enclosing declaration is monomorphized.

Consequences:

- **Parametric checking:** The template body is checked once at declaration with abstract method parameters (allowing `comptime if`/`comptime match`, `reflect.name(T)`, and constraint-guaranteed operations).
- **Specialization checking:** Ownership, `@lifetime`, effects, purity, `Adapts` summaries, and `containsSync`/`isolated`/`synchronized` rules are finalized for each concrete specialization. Errors that depend on concrete type arguments are reported when that specialization is instantiated.
- **Recursive/ polymorphic specializations:** Recursive generic methods terminate via the existing 32-level monomorphization depth limit (`genericRecursionLimitExceeded`); a specialization already in progress is treated as active to avoid infinite recursion.
- **Caching & reflection:** Specialized methods participate in the normal lowered AST/IR/C pipelines. `reflect.params(T.method)`, `reflect.returnType(T.method)`, `reflect.sideEffects(T.method)`, `reflect.isPure`, and annotation queries work on generic method templates and expose the declared generic signature (e.g., method parameter name `"U"`).

---

## 4. `@effects`, `Adapts` & `@lifetime`

- A generic method may declare normal `@effects(...)`/`@banEffects(...)` contracts. The object/union header bound and member effect contract checks apply as for non-generic methods.
- `@effects(<Base>, Adapts)` is allowed on generic methods (including on non-generic owners) unless disallowed by the owner (e.g. synchronized objects). The computed specialization summary is used at concrete call sites and stamped into `invocation` targets.
- `@lifetime(...)` annotations on generic methods are checked with method type parameters in scope and resolved against specialized parameter/return types at monomorphization. Receiver-derived lifetimes participate in call-site provenance and borrow-lock checking.
- On generic unions instantiated with a `containsSync` owner type, a specialized method that declares or derives `@lifetime(self)` is rejected (`with sync-bearing union cannot declare or derive '@lifetime(self)'`), matching concrete sync-bearing union rules.

---

## 5. Static Generic Methods & Owner Type Arguments

`static fn` members use the ordinary static-function pipeline and support method type parameters:

```lila
object Plain {
    public static fn id<U>(x: U) -> U { return x }
}
object Box<T> {
    public static fn id<U>(x: U) -> U { return x }
    public static fn useT<U>(x: T, y: U) -> T { return x }
}

let a := Plain.id<Int>(1)        // method type arg binds U
let b := Box<Int>.id<String>("x") // owner type arg binds T; method type arg binds U
let c := Box<Int>.id("x")        // method U inferred
let d := Box<Int>.useT(5, true)  // U inferred
```

- Explicit `<...>` after `Type.method` binds the method's own type parameters, not the owner's. Owner arguments come from `Owner<Args>` or are inferred from the method signature.
- `Owner<Args>.method<MethodArgs>(...)` uses a dedicated qualified generic call AST node and supports module-qualified owner paths.
- First-class generic static method items still require a non-generic expected function type to infer/bind remaining parameters (`let f: (String) -> String := Box<Int>.id`).
- Generic static requirements and generic typespec method requirements/defaults are specified in Tier 2: see [TYPESPECS_AND_GENERICS.md](TYPESPECS_AND_GENERICS.md#generic-typespec-method-requirements-tier-2). Constrained static calls such as `F.build<Int>(42)` and inferred `F.build(42)` are supported, while `invocation Type.method<...>(...)` (including static requirement targets) remains unsupported.

---

## 6. Interaction Summary

- **Unions:** Generic `fn` and `take fn` methods are supported. `mutating fn` on unions remains rejected. Union `containsSync` non-consuming receiver restrictions, pure-read condition checks, and lifetime rejection apply to specialized calls.
- **Local types:** `local object` and union declarations (including `local object` with generic methods inside generic local functions) work with generic methods; generated invocation/specialization structs inherit locality as usual.
- **Synchronized/isolated objects:** Generic methods are checked under the same visibility, effect-ceiling, borrow, and link-confinement rules as non-generic methods. Specialized synchronized methods run under monitor lowering and are not duplicated from unspecialized templates.
- **Comptime:** `comptime if`/`comptime match` and compile-time method parameters inside generic method bodies are elaborated per specialization; template-level strictness lints aggregate across specializations consistent with generic functions/objects.
