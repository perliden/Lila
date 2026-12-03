# Built-in `Optional<T>` and Standard-Library Threads (`std.threads`)

**Updated: 2 December 2026 — Language & Compiler Specification**

This document captures the complete specification, design decisions, and rationale for two related language and library additions in **LILA**:

1. **Part I — Built-in `Optional<T>`**: A built-in prelude algebraic union for representing optional presence or absence of a value, mirroring `Result<T, E>` while remaining strictly explicit.
2. **Part II — Standard-Library Threads (`std.threads`, originally `LiThreads`) & Caller Side-Effect Reflection**: Moving `launch()` and `join()` out of the compiler's embedded string prelude and hardcoded `LiThread` pseudo-namespace into real `.lila` standard library code backed by thin `LilaVM` intrinsics and two new compile-time caller-effect reflection builtins (`reflect.callerSideEffects()` and `reflect.callerPermitsSideEffect(name)`).

---

## Part I — Built-in `Optional<T>` Type

### 1. Overview & Motivation

LILA previously provided `Result<T, E>` as a built-in prelude union for computations that succeed with a value or fail with an error, while leaving optional/nullable values to ad-hoc user unions (`union Option<T> = | None | Some(value: T)`). Adding `Optional<T>` directly to the language prelude gives every LILA file and standard-library module a single, canonical optional type without requiring an import or duplicate user-defined wrapper unions.

`Optional<T>` intentionally follows the same design philosophy as `Result<T, E>`:
- Absent values are always represented explicitly in the type system (`Optional<T>`), never via null pointers or implicit sentinel values.
- Construction and unwrapping are explicit at every site so data flow, ownership (`single ptr`, `takes`, `deinit`), and exhaustiveness remain clear and predictable.

---

### 2. Design Decisions & Rationale

#### 2.1 Built-in Prelude Union (`Some(value: T) | None`)
- **Decision**: `Optional<T>` is a built-in prelude union defined conceptually as:
  ```lila
  union Optional<T> =
      | Some(value: T)
      | None
  ```
  Wait-free availability: `Optional`, `Some`, and `None` are available everywhere in LILA programs, standard library modules, and interactive REPL sessions without requiring any `import` or `open` statement.
- **Rationale**:
  - Keeping `Optional<T>` in the built-in prelude directly mirrors `Result<T, E>` (`| Ok(value: T) | Err(error: E)`). Standard-library collections, string utilities, environment/filesystem lookups, and user code can all share one `Optional<T>` type and pattern-match `Some(v)` / `None` uniformly.
  - Using `Some(value: T)` and `None` matches established LILA conventions (and mirrors `Result`'s `value` field name on `Ok(value: T)`).
  - Putting `Optional<T>` in the compiler prelude rather than an explicitly imported standard-library module avoids forcing every file that uses an optional parameter or return type to write an import directive, while keeping higher-level combinators (`unwrapOr`, `map`, `andThen`, `filter`, `okOr`, etc.) as pure functions in `std.optional` (`LilaStandardLibrary/std/optional/optional.lila`).

#### 2.2 Explicit Type & Construction Syntax Only
- **Decision**: Values use explicit `Optional<T>` type annotations and explicit `Some(x)` / `None` constructors only. `T?` type shorthand and implicit wrapping of `T` into `Optional<T>` are **not** part of the language.
- **Rationale**:
  - LILA prefers explicit, uniform generic type syntax (`Optional<T>`, `Result<T, E>`, `Array<T>`) over special-purpose type sigils like `T?`.
  - Requiring explicit `Some(x)` and `None` prevents ambiguity with nested optionals (`Optional<Optional<T>>`, where `Some(Some(x))`, `Some(None)`, and `None` are visibly distinct), avoids hidden implicit conversions (consistent with LILA's general rule against implicit numeric or wrapper conversions), and keeps `Optional<T>` completely uniform with `Result<T, E>` (`Ok(x)` / `Err(e)`).

#### 2.3 Standard `match` Only at the Core Language Level
- **Decision**: `Optional<T>` introduces **no** new operators, error-propagation rules, or control-flow syntax at the core language level—unpacking and branching use standard `match` statements.
  - Prefix `try` remains strictly limited to `Result<T, E>` functions and `Result<T, E>` operands.
  - Null-coalescing (`??`), optional binding (`if let`), and optional chaining (`?.`) are intentionally excluded.
- **Rationale**:
  - Keeping `Optional<T>` as a pure built-in union without special-case syntax keeps the parser, type checker, ownership rules, and mental model minimal and orthogonal: every rule that governs unions (`match` exhaustiveness, reachability, `single ptr` moves, `isolated` restrictions, `comptime` evaluation) applies automatically without surprises.
  - Common ergonomics (`isSome`, `isNone`, `unwrapOr`, `unwrapOrElse`, `expect`, `map`, `andThen`, `filter`, `orElse`, `okOr`) are provided cleanly as `@pure` module functions in `std.optional` without complicating core language syntax.

---

### 3. Type Definition, Reserved Name & Restrictions

- **Prelude Registration**: `LilaTypeEnv.init()` registers `Optional<T>` in the root type scope (`definingScopeDepth: 0`) with one unconstrained type parameter `T` and two variants in order:
  1. `Some(value: T)` (1 field named `value` of type `T`)
  2. `None` (0 fields)
- **Reserved Built-In Type Name**: `"Optional"` is included in `LilaType.builtInTypeNames`.
  - Attempting to declare a user `struct Optional`, `union Optional`, `object Optional`, `newtype Optional`, `alias Optional`, `typespec Optional`, `fn Optional`, variable `let Optional` / `var Optional`, or `module Optional` fails at compile time with `cannotRedefineBuiltInType("Optional")`.
- **Direct Constructor Call Disallowed**: Calling `Optional(...)` as a function/type conversion is excluded from `checkTypeCall` and fails at compile time with `undefinedFunction("Optional")`, matching `Result(...)`.
- **`Optional<Void>` Disallowed**: Unlike `Result<Void, E>` (which allows `T = Void` to represent success-with-no-payload vs. failure), `Optional<Void>` is **rejected** at compile time (`typeMismatch(expected: "non-Void type", actual: "Void")`) by LILA's standard generic non-`Void` type argument rule.
  - **Rationale**: A void-carrying optional (`Some(())` vs. `None`) is semantically equivalent to a `Bool` and adds no payload value, whereas `Result<Void, E>` carries an error payload `E` on failure and supports `try` propagation.
- **Generic Arity**:
  - Using `Optional` without type arguments in a type position produces `genericArgumentCountMismatch(name: "Optional", expected: 1, actual: 0)`.
  - Supplying multiple type arguments (`Optional<Int, String>`) produces `genericArgumentCountMismatch(name: "Optional", expected: 1, actual: 2)`.
- **Unconstrained `None`**:
  - Writing `let x := None` without an expected `Optional<T>` type context cannot infer `T` and produces `cannotInferTypeArgument(param: "T", target: "Optional")`.

---

### 4. Construction, Coexistence & Shadowing

#### 4.1 Valid Construction Forms
`Optional<T>` supports all standard LILA generic union construction forms:
- **Inferred from value argument**: `let a := Some(42)` infers `Optional<Int64>`.
- **Contextual literal typing**: `let b: Optional<Int32> := Some(42)` propagates `Int32` to the literal `42`.
- **Contextual `None`**: `let c: Optional<Int> := None`, `return None` (in a function returning `Optional<T>`), or passing `None` to a parameter of type `Optional<T>`.
- **Labeled field syntax**: `Some(value: 7)` or `Optional<Int>.Some(value: 7)`.
- **Qualified forms**: `Optional.Some(7)`, `Optional.None`, `Optional<Int>.Some(7)`, `Optional<Int>.None`.
- **Type aliases**: `alias MaybeInt = Optional<Int>` allows `MaybeInt.Some(9)` and `MaybeInt.None`.

#### 4.2 Coexistence with User Unions & Shadowing
Because `Some` and `None` are common variant names in user code, they are **not** reserved keywords or globally hijacked identifiers:
- If a user defines a union in scope that also declares `Some` or `None` (for example `union Maybe<T> = | Some(v: T) | None`, either in the same file or opened from another module), `LilaModuleSystem` includes `"Optional"` alongside user unions in `.variantCandidates` for `Some` and `None`.
- **Guided disambiguation**: When an expected type (`Optional<T>` vs. `Maybe<T>`) or explicit qualifier (`Optional.Some(...)`, `Maybe.Some(...)`, `Optional<Int>.None`, `Maybe<Int>.None`) is present, construction and `match` patterns resolve unambiguously to the matching union.
- **Ambiguity error**: When both `Optional` and a user union with `Some`/`None` are in scope and `Some(x)` or `None` is written without an expected type or qualifier, compilation fails with `ambiguousVariant`.
- **Lexical shadowing**: A local binding or user type named `Some` or `None` (for example `struct Some { x: Int }` or `let None := 99`) shadows unqualified `Some`/`None`, while qualified `Optional.Some(...)` and `Optional<T>.None` remain available.

---

### 5. Pattern Matching, Equality, Printing, Generics & `comptime`

- **`match` Exhaustiveness & Reachability**:
  - Every `match` over `Optional<T>` must cover both `Some` and `None` (or include a wildcard `_` arm); missing arms report `nonExhaustiveMatch` (`missing: ["None"]` or `["Some"]`), and duplicate or subsumed arms report `unreachableMatchArm`.
  - Nested patterns work seamlessly across `Optional<Optional<T>>`, `Optional<Result<T, E>>`, and `Result<Optional<T>, E>` (including when `Result` values are unpacked via prefix `try`).
- **Structural Equality & Printing**:
  - `Optional<T>` supports structural `==` and `!=` whenever `T` supports equality, and rejects `==`/`!=` at compile time when `T` is or contains a function type.
  - `print` / `println` formats `Optional<T>` using standard union formatting: `Some(value: <formatted>)` and `None`.
- **Generics, `@pure`, `comptime`, and Reflection**:
  - Generic functions (`fn unwrapOr<T>(opt: Optional<T>, fallback: T) -> T`), `@pure` functions, `comptime fn`s, and `comptime { ... }` blocks support `Optional<T>` fully.
  - `reflect.isUnion(Optional<Int>)` is `true`, `reflect.kind(Optional<Int>)` is `"union"`, and `reflect.variants(Optional<Int>)` yields two variants: `Some` (1 field `"value"` of type `Int64`) and `None` (0 fields).

---

### 6. Ownership, Pointers, `deinit`, Isolation & Zero-Field Rvalue Semantics

- **Non-Copyable Payloads & Cleanup**:
  - `Optional<single ptr Resource>` (or `Optional<StructWithDeinit>`) is non-copyable (`LP011`).
  - Matching on an rvalue expression (`match makeResource(true) { ... }`) transfers ownership into the arm and runs `deinit` deterministically when the value drops at arm exit for `Some`, while doing nothing for `None`.
  - Matching by value on an addressable variable (`let a := makeResource(); match a { ... }`) is rejected with `LP011`.
- **Zero-Field Variant Constructors Are Not Addressable Storage Paths**:
  - **Rationale**: In LILA's module system and parser, an unqualified zero-field variant (`None`) and a qualified zero-field variant (`Optional.None`) can appear in the AST as `.variable("None")` (single-file) or `.memberAccess(target: .variable("Optional"), member: "None")` before type checking lowers them to `.constructUnion(...)`.
  - Previously, `LilaPointerChecker.isAddressablePath(_:)` treated every `.variable` and `.memberAccess` chain as an addressable storage path without checking whether the root was actually a bound variable in `ctx.env`. That caused returning, assigning, or matching `None` / `Optional.None` on a non-copyable union like `Optional<single ptr Resource>` to fail falsely with `LP011: cannot copy non-copyable value`.
  - `LilaPointerChecker.isAddressablePath(_ expr: LilaExpr, ctx: CheckContext)` therefore requires `.variable(let name)` to resolve to an actual variable binding via `ctx.env.lookupVariable(name) != nil` (while `.selfRef` remains addressable). Zero-field union constructors (`None`, `Optional.None`) are treated as fresh rvalues, never addressable paths.
- **Object Isolation & Threads**:
  - `isolated` object fields reject `Optional<multiple ptr T>` and reject by-value `match` on `isolated` non-copyable `Optional<single mut ptr T>` fields.
  - `Optional<T>` is transferable across `std.threads.launch` / `std.threads.join` whenever `T` is transferable.
- **Modules & Visibility**:
  - Public functions returning `Optional<PrivateType>` are rejected by public-signature visibility checks (`publicSignatureExposesLessVisibleType`).

---

### 7. `Optional<T>` Examples (Current Syntax)

```lila
open std.optional

fn findPositive(n: Int) -> Optional<Int> {
    if n <= 0 {
        return None
    }
    return Some(n)
}

fn toResult(opt: Optional<Int>) -> Result<Int, String> {
    match opt {
        Some(v) => { return Ok(v) }
        None => { return Err("missing value") }
    }
}

fn dividePositive(a: Int, b: Int) -> Result<Optional<Int>, String> {
    let divisor := try toResult(findPositive(b))
    if a mod divisor == 0 {
        return Ok(Some(a div divisor))
    }
    return Ok(None)
}

fn main() {
    let a: Optional<Int32> := Some(42)
    let b := Optional<Int32>.None
    println(a)                  // Some(value: 42)
    println(b)                  // None
    println(unwrapOr(a, 0))     // 42

    match dividePositive(20, 4) {
        Ok(Some(q)) => { println(q) }
        Ok(None) => { println("not divisible") }
        Err(e) => { println(e) }
    }
}
```

---

## Part II — Standard-Library Threads (`std.threads`, originally `LiThreads`) & Caller Side-Effect Reflection

### 1. Overview, Motivation & Module Evolution

In Phase 1 concurrency, `LiThread.launch` was implemented as a compiler-hardcoded embedded string (`concurrencyPreludeSource` inside `LilaTypeChecker.swift`), dispatched via a special-case `LiThread` pseudo-type, while `join` was a hardcoded built-in function in `LilaTypeChecker.swift`.

The goal of this change is to move thread launching and joining out of hardcoded compiler magic and into the standard library written directly in LILA—using `comptime` reflection for static safety checks and calling compiler/VM intrinsics only for the unavoidable runtime primitives (spawning a thread task and joining a thread handle).

**Module Naming History (`LiThreads` -> `std.threads`)**:
- This feature was originally specified and implemented as the standalone standard-library module `LiThreads` (`LilaStandardLibrary/LiThreads.lila`), exposing `LiThreads.launch` and `LiThreads.join` (or `launch` / `join` via `open LiThreads`).
- When LILA subsequently reorganized all standard library modules under the reserved `std` namespace (`Specifications/STANDARD_LIBRARY.md`), `LiThreads` was migrated directly into `std.threads` (`LilaStandardLibrary/std/threads/threads.lila`), preserving the exact same LILA-implemented architecture, caller-effect reflection, transferability checks, and intrinsic boundary.

---

### 2. Design Decisions & Rationale

#### 2.1 Complete Replacement of `LiThread.launch` (No Compatibility Alias)
- **Decision**: The old built-in `LiThread.launch` pseudo-method and the reserved `"LiThread"` entry in `LilaType.builtInTypeNames` are **removed completely**. Thread operations live solely in the standard-library module (`std.threads.launch`, `std.threads.join`, or unqualified `launch` / `join` after `open std.threads`).
- **Rationale**:
  - Keeping `LiThread` as a hardcoded pseudo-type created a special case in `LilaAST.swift` and `LilaTypeChecker.swift` where `LiThread` was neither a real object nor a real module.
  - Removing it completely ensures that thread functions follow LILA's normal module system, visibility rules, `open` importing, and standard-library organization, and prevents user confusion between a legacy built-in namespace and the standard library module.
  - Note: Core concurrency *types* (`Invocation<R>` and `LiThreadHandle<R>`) remain built-in types in `LilaType.builtInTypeNames` because their single-use pointer lifetime, effect annotations on `Invocation<R>`, and `takes` semantics are enforced directly by the type and pointer checkers.

#### 2.2 Moving `join()` Into the Threads Module While Keeping `execute()` Global
- **Decision**:
  - `join()` is moved into the threads module (`std.threads.join`) and written in LILA as a thin generic wrapper around the internal compiler/VM intrinsic `__joinThread`.
  - `execute(takes inv)` remains a global built-in alongside `invocation f(...)` and `Invocation<R>`.
- **Rationale**:
  - `join` is specifically part of thread handle management (`LiThreadHandle<R>`) and belongs symmetrically with `launch` in the same threads module.
  - Writing `join` in LILA (`public fn join<R>(takes handle: single ptr LiThreadHandle<R>) -> R = __joinThread(takes handle)`) works cleanly for `R = Void` as well as value/pointer types because `typeParamAllowsVoid` already permits `R = Void` when `R` appears inside `LiThreadHandle<R>` and the return type. Calling `std.threads.join` from a `@pure` function remains rejected because `__joinThread` is non-`@pure`.
  - By contrast, `execute` is the primitive consumer for deferred `Invocation<R>` objects (which are single-thread language primitives independent of spawning threads) and requires dynamic caller-effect forwarding (`requireEffects(invEff)` and `requirePureCall(calleeIsPure: invPure)`) tied directly to the `Invocation<R>` type rather than thread scheduling.

#### 2.3 Moving Caller Side-Effect Checking Into LILA via `reflect.callerSideEffects()` & `reflect.callerPermitsSideEffect(name)`
- **Decision**:
  - New `comptime` reflection builtins `reflect.callerSideEffects()` and `reflect.callerPermitsSideEffect(name)` are added so `std.threads.launch` performs **both** transferability checking and caller side-effect enforcement directly in LILA inside its `comptime { ... }` block.
  - Local-access taint checking (`LP005` when an `Invocation` variable is tainted by captured `local` access along a control-flow path even when parameter metadata alone does not show `local`) remains in the compiler for `std.threads.launch`.
- **Rationale**:
  - Previously, caller side-effect enforcement for `launch` was hardcoded in Swift (`if sig.canonicalName == "__LiThread_launch" { try requireEffects(...) }`), which meant `launch` could not truly be expressed as a self-contained LILA `takes comptime` function.
  - Because `launch`'s parameter type accepts `@sideEffects(IO, Environment, Time, Random) Invocation<R>`, a caller with `@sideEffects(none)` is permitted by normal subtyping to pass an `Invocation<R>` carrying `IO.Console` into `launch`. Without checking the *caller's* permitted effects, a `@sideEffects(none)` function could smuggle `IO`, `Time`, `Random`, or `Environment` side effects onto a worker thread.
  - Adding `reflect.callerSideEffects()` and `reflect.callerPermitsSideEffect(name)` turns effect-forwarding verification into a general-purpose `comptime` reflection capability usable by `std.threads.launch` and any future effect-forwarding `takes comptime` library function, eliminating compiler special-casing for thread effect checks.
  - Keeping local-access taint checking in the compiler is appropriate because local-access taint tracks control-flow and alias provenance across `Invocation` variables (`LP005` pointer lifetime safety), which is part of LILA's static pointer/lifetime checker rather than effect reflection.

---

### 3. Caller Side-Effect Reflection (`reflect.callerSideEffects()` & `reflect.callerPermitsSideEffect(name)`)

#### 3.1 Signatures & Semantics
Inside any `comptime` context (`comptime { ... }`, `comptime expr`, or `comptime fn` invoked from one):

| Reflection Call | Return Type | Behavior |
|---|---|---|
| `reflect.callerSideEffects()` | `Array<String>` | Returns the sorted names of the side-effect categories permitted in the enclosing runtime caller (e.g., `["IO.Console"]`, `["Environment", "IO", "Random", "State", "Time"]`). |
| `reflect.callerPermitsSideEffect(name)` | `Bool` | Hierarchy-aware check returning `true` iff the enclosing runtime caller permits side effect `name` (e.g., returns `true` for `"IO.Console"` when the caller permits `"IO"`; returns `false` for unrecognized effect names). |

Validation rules:
- `reflect.callerSideEffects()` takes 0 arguments (passing a type or value argument fails with `argumentCountMismatch`).
- `reflect.callerPermitsSideEffect(name)` takes 1 `String` expression argument (passing a type argument or wrong argument count fails with `argumentCountMismatch`; non-`String` fails with `typeMismatch`).
- Both calls are rejected outside `comptime` contexts (`'reflect.<method>' can only be used in a 'comptime' context`).

#### 3.2 Enclosing Caller Effect Resolution
During `comptime` evaluation, the evaluator tracks `currentCallerEffects`:
1. **Top-level `comptime { ... }` blocks**: `currentCallerEffects` is `.none`.
2. **Entry point `main()`**: Unannotated `main` defaults to `.all` (`IO, Environment, Time, Random, State`); annotated `main` uses its declared effects (or `.none` if `@pure`).
3. **Regular functions & `object` / `synchronized object` members**:
   - Unannotated functions default to `.none`; annotated functions use their declared `@sideEffects(...)` (or `.none` if `@pure`).
   - Object `init`, `deinit`, methods, and `operator`s inherit the enclosing object's effect bound unless further restricted (or `.none` if `@pure`); field default initializers evaluate with `.none`.
4. **Specialized `takes comptime` functions (e.g., `std.threads.launch`)**:
   - At each call site to a `takes comptime` function, the type checker records `callerAllowedEffects = ctx.currentAllowedEffects` in `specializedCallerEffects[monoName]`.
   - When `LilaVMComptimeEvaluator` lowers and runs the `comptime` blocks inside that specialized function, `currentCallerEffects` is set to `specializedCallerEffects[monoName]` rather than the library function's own `@sideEffects(none)` signature!
   - Because `currentCallerEffects` is part of evaluator state during `comptime` lowering, calling helper `comptime fn`s from inside a `comptime` block also inherits the enclosing caller's effects dynamically.

#### 3.3 Specialization Key Must Include Caller Effects (`__eff<...>`)
- **Critical Invariant**: When the compiler monomorphizes/specializes a `takes comptime` function, its specialization key (`monoName`) **must** include the caller's permitted effects alongside the type arguments and invocation descriptor fingerprint:
  ```text
  std.threads.launch__mono<...>__inv<...>__eff<IO.Console>
  ```
- **Rationale**: Suppose an `@sideEffects(IO.Console)` function calls `std.threads.launch(invocation talk("ok"))`, and later in the same program an `@sideEffects(none)` function calls `std.threads.launch(invocation talk("nope"))`. Both calls pass the exact same worker function `talk`, the same `R = Void`, and the same invocation fingerprint.
  - If `monoName` did not include `__eff<...>`, the second call would reuse the cached specialization compiled for the first caller, skipping `std.threads.launch`'s `comptime` block and allowing `@sideEffects(none)` to launch an `IO.Console` worker undetected!
  - Keying specializations by `__eff<callerAllowedEffects>` guarantees that each distinct caller effect permission set is independently checked by `comptime`.

---

### 4. Standard-Library Implementation & Compiler/VM Boundary

#### 4.1 `LilaStandardLibrary/std/threads/threads.lila`
The thread module is implemented in LILA as follows:
- **Caller Effect Check** (`launch`):
  - Loops over `reflect.sideEffects(function)` and checks `if not reflect.callerPermitsSideEffect(eff) { compileError(...) }`.
  - Note: `@pure` callers are also rejected by normal call-site purity checking (`requirePureCall`) because `launch` and `join` are not marked `@pure`.
- **Invocation `@sideEffects(State)` Exclusion**:
  - `launch`'s parameter type is `takes comptime function: single ptr @sideEffects(IO, Environment, Time, Random) Invocation<R>`.
  - Because `State` is intentionally omitted from the parameter's effect bound, any invocation of a `@sideEffects(State)` function (accessing mutable `var` globals) is rejected statically at the call site before `launch` is even specialized.
- **Transferability Check** (`fileprivate comptime fn checkTypeTransferable`):
  - Inspects every parameter type in `reflect.params(function)` and the return type `reflect.returnType(function)`:
    - Rejects any `local` pointer (`local ptr`, `local mut ptr`, `local multiple ptr`) anywhere in a type.
    - Rejects any `multiple mut ptr` anywhere in a type (immutable `multiple ptr` is permitted).
    - Recurses structurally through pointers (`reflect.pointee`), arrays (`reflect.elementType`), `newtype`s (`reflect.underlyingType`), `struct`s and `object`s (`reflect.fields`), and `union`s (`reflect.variants` / `fieldTypeHandle`), tracking visited type names to handle recursive/mutually recursive unions and types without infinite recursion.
    - Calls `compileError(...)` with a descriptive message if any non-transferable type is found.
  - Note: Un-transferred `single [mut] ptr` arguments are already rejected when building the `invocation` or passing arguments (`LP002`/`LP011`), and `Invocation` / `LiThreadHandle` values are non-copyable/non-sendable.
- **Thin Intrinsics**:
  - `launch` finishes by returning `__spawnUnchecked(takes function)`.
  - `join` returns `__joinThread(takes handle)`.

#### 4.2 Compiler & VM Responsibilities
The compiler and `LilaVM` retain only the minimal primitives that cannot be expressed in user-level LILA:
1. **Intrinsic Gating**:
   - Both `__spawnUnchecked` and `__joinThread` require `ctx.isInsideStdlib` (otherwise `intrinsicRestrictedToStdlib`) **and** `ctx.isInsideStdThreadsModule` (i.e., canonical name prefixed by `std.threads.`, otherwise `undefinedFunction`).
   - Direct calls to `__spawnUnchecked(...)` or `__joinThread(...)` from user code or from other stdlib modules fail to compile.
2. **Local-Access Taint Check (`LP005`)**:
   - In `specializeAndEmitFunctionCall`, when `sig.canonicalName == "std.threads.launch"`, the compiler checks `(meta.containsLocal or desc.containsLocalAccess)` and throws `pointerError(code: .LP005, message: "invocation containing local access cannot cross threads")`.
3. **VM Execution (`LilaIR` / `LilaVM`)**:
   - `__spawnUnchecked` lowers to `IRIntrinsic.spawnUnchecked`, which consumes the `Invocation<R>`, spawns a concurrent Swift `Task` running on `LilaVM` with a thread-local execution context (`LiThread-N`), and returns `single ptr LiThreadHandle<R>`.
   - `__joinThread` lowers to `IRIntrinsic.joinThread`, which consumes `single ptr LiThreadHandle<R>`, awaits completion, propagates any unhandled worker `threadError`, and returns `R`.
4. **Standard Library Loading & REPL Persistence**:
   - `LilaModuleSystem.loadStandardLibraryParsedFiles` enumerates and loads all `.lila` files under `LilaStandardLibrary/` deterministically, making `std.threads` (and all sibling `std.*` modules) automatically discoverable without manual per-file compiler tables.
   - In interactive REPL mode, stdlib `comptime fn` declarations are preserved in `cachedComptimeDecls` before pass-5 lowering strips `comptime fn`s from runtime code, ensuring `std.threads.launch` continues to evaluate its `comptime` helpers on turn 2 and beyond.

---

### 5. `std.threads` & Caller-Effect Reflection Examples (Current Syntax)

```lila
open std.threads

struct Packet {
    id: Int
    deinit { println(id) }
}

@pure fn compute(x: Int) -> Int = x * 3

@sideEffects(IO.Console)
fn logWorker(msg: String) {
    println(msg)
}

fn bump(takes p: single ptr Packet) -> single ptr Packet {
    return Packet(id: p.id + 10)
}

@sideEffects(IO)
fn checkCallerEffects() {
    comptime {
        let effs := reflect.callerSideEffects()
        if effs.count() != 1 or effs[0] != "IO" {
            compileError("expected IO in callerSideEffects")
        }
        if not reflect.callerPermitsSideEffect("IO.Console") {
            compileError("expected IO to permit IO.Console")
        }
    }
}

fn main() {
    checkCallerEffects()

    let h1 := launch(invocation compute(14))
    let h2 := std.threads.launch(invocation logWorker("worker-log"))
    let pkt: single ptr Packet := Packet(id: 5)
    let h3 := launch(invocation bump(takes pkt))

    let r1 := join(takes h1)
    std.threads.join(takes h2)
    let r3 := join(takes h3)

    println(r1)     // 42
    println(r3.id)  // 15
}
```

Examples rejected at compile time:
```lila
// 1. Effect smuggling blocked by std.threads.launch via reflect.callerPermitsSideEffect:
@sideEffects(IO.Console) fn talk() { println("hi") }
@sideEffects(none) fn smuggle() {
    let _ := std.threads.launch(invocation talk()) // Compile error: requires 'IO.Console'
}

// 2. Direct intrinsic access blocked outside std.threads:
fn bypass() {
    let _ := __spawnUnchecked(invocation compute(1)) // Compile error
}

// 3. @pure callers cannot launch or join threads:
@pure fn badJoin(takes h: single ptr LiThreadHandle<Int>) -> Int {
    return std.threads.join(takes h) // Compile error: pureViolation
}
```
