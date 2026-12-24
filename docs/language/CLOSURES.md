# First-Class Functions & Closures

This document specifies LILA's first-class function types, explicit closure capture syntax, three closure ownership categories, inference rules, statement-level `where`, and v1 limits. For a concise overview, see [LANGUAGE_REFERENCE.md](../LANGUAGE_REFERENCE.md#first-class-function-types--closures).

---

## 1. Function Types

A first-class function type is written:

```text
[@sideEffects(...) | @forbidSideEffects(...)] (P1, P2, ...) -> R
```

- Parameter names are not part of the type; `->` is right-associative (`() -> (Int) -> Int`).
- Default parameter values (`:= expr`) are **not** allowed in function types or closure parameter lists. Calling through a function variable, parameter, or closure is positional-only (passing a labeled argument is a compile-time error).
- Referencing a named function with default parameters as a value (`let f := createWindow`) yields its full-arity function type (`(String, Int, Int, Bool, Bool) -> Window`); defaults do not synthesize partial-application wrappers or overloads.
- Unannotated function types default to `@forbidSideEffects(Globals)` (`Outside, Concurrency, Blocking`).
- **`Frozen` rule:** Plain function types satisfy `Frozen` iff they carry **no ambient effects** (`@sideEffects(Pure)` or `@sideEffects(Contained)`). Ambient-effectful function types, owned closure pointers (`single const ptr (...) -> R`), and local closure pointers (`view (...) -> R`) do **not** satisfy `Frozen`.
- Named functions and copyable closures are value-typed references. Built-in `==`/`!=`, `print`/`println`, and uninstantiated generic function values are unsupported.
- Function-type subtyping is contravariant in parameters, covariant in return type, and covariant in effect sets (`actualEffects ⊆ expectedEffects`).

---

## 2. Closure Syntax & Explicit Captures

Anonymous closures:

```lila
fn (x: Int) -> Int = x + 1
fn [threshold] (x) { return x >= threshold }
```

Named local closures (inside function bodies or statement-level `where` clauses):

```lila
fn labeler [take tag] (n: Int) -> String = tag.text ++ ":" ++ std.convert.intToString(n)
```

- Omit `[...]` when non-capturing (empty `[]` is a syntax error).
- Every captured enclosing local, parameter, or `self` must be listed explicitly in `[...]`:
  - **Value / read-only path capture:** `[x]`, `[cfg.scale]`, `[limit := cfg.maxItems]`
  - **Shared or borrowed capture:** `[sharedPtr]`, `[sliceView]`
  - **Ownership transfer:** `[take ptrVar]` (for `single (const | mut) ptr T`) or destructive `[take optVar]` (for mutable `Optional<single (const | mut) ptr T>`)

---

## 3. Three Closure Ownership Categories

LILA reuses its existing pointer and borrow tiers—no separate closure-kind keyword exists:

| Category | Type | When Produced |
| :--- | :--- | :--- |
| **Copyable function value** | `@sideEffects(...) (P...) -> R` | Non-capturing closures, and `@sideEffects(Pure)` closures capturing copyable `Escapable & NoDeinit` values or `multiple const ptr`. |
| **Owned closure** | `single const ptr (P...) -> R` | Non-`Pure` capturing closures (including default `@forbidSideEffects(Globals)` and `@sideEffects(Contained)`), and `@sideEffects(Pure)` closures capturing a `single (const \| mut) ptr` via `[take p]`. Moved with `take`, borrowable as `view`. |
| **Local non-escaping closure** | `view (P...) -> R` | Closures capturing any `!Escapable` value (`view U`, `local Slice<U>`, `Optional<view U>`) or read-only `link T` inside an `isolated object`. Requires all captures to satisfy `Copyable & NoDeinit` and cannot escape its call site. |

---

## 4. Inference & Statement-Level `where`

- **Local argument closures** passed directly to call arguments (such as `map`, `filter`, `fold`, `withSlice`, `withMutSlice` inline or via statement-level `where`) allow `Outside`, `Concurrency`, and `Blocking` effects in their body, infer omitted parameter types and return type from context, and infer `@sideEffects(Pure)` (when effect-free and purity-compliant), `@sideEffects(Contained)`, or their narrowed `usedEffects` set.
- **Standalone closures** default to `@forbidSideEffects(Globals)` when unannotated, require explicit parameter types, and require `-> ReturnType` on `= expr` bodies.
- **Statement-level `where`:** Attaches named local closure/helper `fn` declarations to a single statement (e.g., passing a named callback to `withSlice` or `map` while keeping the call site readable). Only `fn` declarations are permitted in statement-level `where` in v1.

---

## 5. v1 Effect & Capture Limits

- **Effects:** v1 closures allow `@sideEffects(Pure)`, `@sideEffects(Contained)`, and any `Outside`/`Concurrency`/`Blocking` subset. `Globals`, `Globals.Read`, and `Globals.Write` are rejected in closures.
- **`NoDeinit` capture rule:** All captures must satisfy `NoDeinit` (uniformly permitting `view U`, `local Slice<U>`, and `Optional<view U>` while rejecting `deinit` types such as `Guard<view Int>`, `Invocation<R>`, `LiThreadHandle<R>`, and channel endpoints).
- **Disallowed captures/operations in v1:**
  - `!NoDeinit` types.
  - `synchronized object` / `sync (const | mut) ptr` (or containers holding it).
  - `isolated` fields (except read-only `link T` in non-escaping `view (...) -> R` callbacks inside `isolated object`).
  - `mut` borrows (`mut U`, `local MutSlice<T>`).
  - Bare non-copyable composites.
  - Mixing local/`link` captures with `[take p]`.
  - Mutating captured value copies or applying `take` to captured `single` pointers inside the closure body.
  - Passing closures to `invocation` or `std.threads.launch`.
- Non-capturing nested `fn` declarations inside function bodies should live in function-level `where` clauses (warned as `[nestedNonCapturingFunction]` under `moderate` and `laborious`).
