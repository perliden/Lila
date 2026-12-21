# LILA Side-Effect System Reorganization: Globals, Outside Default & Strictness Integration

**Status**: Finalized implementation specification  
**Scope**: Rename `State` (`State.Read` / `State.Write`) to `Globals` (`Globals.Read` / `Globals.Write`), introduce the `Outside` umbrella effect, change the default effect set for unannotated functions, objects, unions, typespec method/operator requirements, closures, function types, and `Invocation<R>` from `none` to `Outside`, define canonical effect-set formatting and redundancy rules, migrate side-effect reflection APIs to the built-in `ReflectSideEffect` union, update `std.threads.launch`, and add actionable effect-documentation diagnostics to `@strictness(moderate)` and `@strictness(laborious)`.

**Design Principle**: The type-system semantics of side effects are identical across all `@strictness(...)` levels. Memory-soundness checks (`Globals`) are always enforced; `@strictness(...)` controls only how explicitly external effects (`Outside`), functional-core boundaries (`@pure` / `@sideEffects(none)`), and redundant annotations are checked.

---

## 1. Reorganized Effect Hierarchy

Built-in effect categories are split into two disjoint top-level domains—internal global memory (`Globals`) and everything external to the program (`Outside`)—plus `none`:

- **`Globals`** (renamed from `State`) — mutable top-level `var` globals, and mutation through an immutable `let` global owning `single mut ptr T`:
  - `Globals.Read` — reading or read-only borrowing a mutable top-level `var` global (reads, indexing/slicing, non-mutating methods, `view`, `for` / `for view`, or read-only `match`).
  - `Globals.Write` — whole-variable reassignment (`g := expr` when `expr` does not read `g`), or mutating through an immutable `let` global owning `single mut ptr T`. Compound read-modify-write operations (`g.f := v`, `g[i] := v`, `mutating fn` on `g`, `mut g`, `for mut`, `take g` / `take g.slot`) require both `Globals.Read` and `Globals.Write`.
  - `Globals` subsumes both `Globals.Read` and `Globals.Write` (equivalent to `@sideEffects(Globals.Read, Globals.Write)`).
  - Reading immutable top-level `let` globals requires no effect (except mutating through a `let` global owning `single mut ptr T`, which requires `Globals.Write`).
  - Migration error: writing `State`, `State.Read`, or `State.Write` in `@sideEffects(...)` emits a compile-time error: `"'State' side effect was renamed to 'Globals'; use 'Globals', 'Globals.Read', or 'Globals.Write'"`.
- **`Outside`** — umbrella category for all effects external to the program's memory:
  - `IO` (permits all `IO` subcategories):
    - `IO.Console` (required for built-in `print`, `println`, `eprintln`, and console I/O)
    - `IO.FileSystem`
    - `IO.Network`
  - `Environment`
  - `Time`
  - `Random`
  - Flat child spelling: `Outside.` is not a prefix on its children. Write `@sideEffects(Outside)`, `@sideEffects(IO)`, `@sideEffects(IO.Console)`, `@sideEffects(Time)`, etc. Writing `Outside.IO`, `Outside.IO.Console`, or `Outside.Time` is a compile-time error with a hint: `"write '<Child>' directly without the 'Outside.' prefix"`.
- **`none`** — permits neither `Globals` nor `Outside` (still allows local variable, `mut` parameter, and `mutating fn` `self` mutation, unlike `@pure`). Cannot be combined with other categories.

### Bitmask Representation (`SideEffectSet` / `LilaEffectSet`)

In the compiler, effects are represented as a `UInt16` `OptionSet`:

```swift
struct SideEffectSet: OptionSet {
    let rawValue: UInt16

    static let ioConsole    = SideEffectSet(rawValue: 1 << 0)
    static let ioFileSystem = SideEffectSet(rawValue: 1 << 1)
    static let ioNetwork    = SideEffectSet(rawValue: 1 << 2)
    static let environment  = SideEffectSet(rawValue: 1 << 3)
    static let time         = SideEffectSet(rawValue: 1 << 4)
    static let random       = SideEffectSet(rawValue: 1 << 5)
    static let globalsRead  = SideEffectSet(rawValue: 1 << 6)
    static let globalsWrite = SideEffectSet(rawValue: 1 << 7)

    static let none: SideEffectSet    = []
    static let io: SideEffectSet      = [.ioConsole, .ioFileSystem, .ioNetwork]
    static let outside: SideEffectSet = [.io, .environment, .time, .random]
    static let globals: SideEffectSet = [.globalsRead, .globalsWrite]
    static let all: SideEffectSet     = [.outside, .globals]
}
```

---

## 1.1 Canonical Formatting, Pretty-Printing & Redundant Combinations

### Canonical Effect-Set Formatting (`SideEffectSet.canonicalString`)

Every diagnostic, pretty-printed function/invocation type, and strictness suggestion formats a `SideEffectSet` using one deterministic algorithm:

1. **Empty set**: If `set == .none`, render as `none`.
2. **Outside domain** (always emitted before `Globals`):
   - If `set` contains all `Outside` bits (`.ioConsole`, `.ioFileSystem`, `.ioNetwork`, `.environment`, `.time`, `.random`) → emit `Outside`.
   - Otherwise, emit present `Outside` members in this fixed order:
     1. If all three `IO.*` bits are set → emit `IO`; else emit present bits in order: `IO.Console`, `IO.FileSystem`, `IO.Network`.
     2. `Environment`
     3. `Time`
     4. `Random`
3. **Globals domain**:
   - If both `.globalsRead` and `.globalsWrite` are set → emit `Globals`.
   - Otherwise, emit `Globals.Read` or `Globals.Write` if set.
4. **Separator**: Join emitted tokens with `", "` (e.g., `IO.Console, Time, Globals.Read` or `Outside, Globals`).

### Pretty-Printing Function & Invocation Types

- `@pure`: prints `@pure (P...) -> R` / `@pure Invocation<R>`.
- Default `@sideEffects(Outside)` (`effects == .outside`): prints bare `(P...) -> R` / `Invocation<R>`.
- Any other non-pure effect set (including `.none`): prints `@sideEffects(\(effects.canonicalString)) (P...) -> R` / `@sideEffects(\(effects.canonicalString)) Invocation<R>`.

### Overlapping & Redundant Annotations

- **Hard errors (all strictness levels)**:
  - Combining `none` with any other category (e.g., `@sideEffects(none, Time)`) is a compile-time error.
  - Combining `@pure` with any non-empty `@sideEffects(...)` is a compile-time error.
- **Set-union semantics**: All other overlapping or duplicate lists (e.g., `@sideEffects(Time, Time)`, `@sideEffects(Outside, IO.Console)`, `@sideEffects(IO, IO.Network)`, `@sideEffects(Globals, Globals.Read)`) are semantically valid and normalize via bitwise union to their canonical `SideEffectSet`.
- **Targeted redundancy warnings (`moderate` and `laborious` only; silent in `easy`)**:
  - Duplicate entry: `@sideEffects(Time, Time)` → `warning: [redundantSideEffects] duplicate side effect 'Time' in '@sideEffects(...)'`
  - Subsumed child: `@sideEffects(Outside, IO)` or `@sideEffects(Globals, Globals.Read)` → `warning: [redundantSideEffects] redundant side effect 'IO' is already covered by 'Outside'`
  - **No warning on explicit sibling lists**: Spelling out `@sideEffects(Globals.Read, Globals.Write)` or `@sideEffects(IO.Console, IO.FileSystem, IO.Network)` normalizes cleanly without emitting a redundancy warning, so programmers can remain explicit when desired.

---

## 2. Default Permissions & Exact-Allowlist Semantics

### Defaults Table

| Declaration / Context | Unannotated Default | Notes |
|---|---|---|
| Top-level/nested `fn`, methods on normal / `local` / `isolated` `object`, `union` methods | `@sideEffects(Outside)` | Forbids `Globals`; permits all external effects |
| Normal / `local` / `isolated` `object` header, `union` header | `@sideEffects(Outside)` | Members inherit the type's effective bound unless explicitly narrowed |
| Behavioral `typespec` method / operator requirements | `@sideEffects(Outside)` (built-in `Equatable`, `Comparable`, `Hashable` declare `@sideEffects(none)`) | User implementations must satisfy a subset of the requirement's effective bound |
| Function types (`(T) -> R`), `Invocation<R>`, and standalone closures | `@sideEffects(Outside)` | Allows `IO`/`Time`/etc. while still rejecting `Globals` by default |
| Local argument closures (`map(...)`, `withSlice(...)`, etc.) | Body permits `Outside`; infers `@pure` or narrowed `usedEffects` | Unannotated local closures infer `@pure` when pure, or their used effect subset otherwise |
| `where` helper functions | Inherits enclosing declaration's bound | May explicitly narrow (e.g., `@pure` or `@sideEffects(none)`); cannot widen beyond enclosing bound |
| `synchronized object` | `@sideEffects(none)` | Keeps I/O out of monitor locks unless explicitly opted in via `@sideEffects(IO)` etc.; always rejects `Globals` and `@pure` |
| Top-level `fn main()` & REPL statements | `@sideEffects(Outside, Globals)` | Full permissions by default; explicit annotation on `fn main()` restricts it |
| `comptime` functions / blocks / expressions | `@sideEffects(none)` | Rejects both `Globals` and `Outside` |

> **Future Note (`synchronized object` I/O)**: Currently, `synchronized object` may opt in to any `Outside`-subset `@sideEffects(...)` (such as `IO` or `IO.Console`). In a future revision, this opt-in will be restricted to **non-blocking I/O** so monitor locks cannot stall threads on blocking operations.

### Exact-Allowlist Rule

An explicit `@sideEffects(...)` annotation replaces the default completely—it never merges with `Outside`:
- `@sideEffects(Time)` → permits only `Time` (forbids `IO`, `Random`, `Environment`, `Globals`).
- `@sideEffects(Globals.Read)` → permits only `Globals.Read` (forbids `Outside` and `Globals.Write`).
- `@sideEffects(IO.Console, Globals)` → permits `IO.Console`, `Globals.Read`, and `Globals.Write`.
- `@sideEffects(Outside, Globals)` → permits all effects.
- `@sideEffects(none)` → permits no `Globals` and no `Outside`.
- `@pure` → implies `@sideEffects(none)` plus existing purity rules (no `mut` parameters, no `mutating fn`, no mutating `self` or non-local state, and all callees must be `@pure`).

### Closure Effects & Ownership Tiers

- Closures support `@pure` and any `Outside`-subset `@sideEffects(...)`, while v1 continues to reject `Globals` (`Globals`, `Globals.Read`, `Globals.Write`) on closures.
- Unannotated standalone closures default to `@sideEffects(Outside)`.
- Unannotated local argument closures allow `Outside` effects in their body and infer `@pure` when effect-free and purity-compliant, or their narrowed `usedEffects` set otherwise (keeping `map(arr, fn (x) = x + 1)` `@pure` and `withSlice(..., fn (s) { println(...) })` `@sideEffects(IO.Console)`).
- Existing closure ownership tiers remain unchanged:
  - Non-capturing closures and `@pure` closures capturing copyable values or `multiple const ptr` remain copyable function values.
  - Capturing non-pure closures (including default `Outside` and `@sideEffects(none)`) and `@pure` closures capturing `single` pointers receive `single const ptr` ownership (or `view (...) -> R` if capturing local borrows).

---

## 3. Core Soundness Invariants (`State` → `Globals`)

Every compile-time soundness check that previously referenced `State` switches 1-to-1 to `Globals` with zero weakening:
- **Mutable global borrow locks**: While a mutable top-level `var` global holds an active Read lock (from `view`, `Slice`, `at`, `tryAt`, `for view`, or read-only `match`), calls whose effective effects include `Globals.Write` or `Globals` are rejected; calls with `Globals.Read`, `Outside`, `none`, or `@pure` are allowed. While it holds an active Exclusive lock (`mut`, `MutSlice`, `atMut`, `tryAtMut`, `splitAtMut`, `for mut`), all `Globals` effects (`Globals`, `Globals.Read`, `Globals.Write`) are rejected.
- **Pure-read conditions & short-circuit RHS (Level 1)**: `if` / `else if` conditions, `match` arm `if` guards, and the right-hand side of `and` / `or` forbid `Globals.Write` / `Globals` (alongside `take`, `mut` arguments, `mutating fn` calls, opaque `sync mut ptr` passing, and Exclusive-reborrow by-value passing), while permitting `Globals.Read` and `Outside` effects.
- **Thread safety (`std.threads.launch`)**: Statically rejects tasks/callees with `Globals`, `Globals.Read`, or `Globals.Write` via compile-time reflection; `Outside` effects remain permitted on worker threads.
- **`synchronized object`**: Defaults to `@sideEffects(none)`, forbids `@pure` on headers/methods, and rejects all `Globals` effects (`Globals`, `Globals.Read`, `Globals.Write`) on methods and headers.
- **`comptime`**: Rejects both `Globals` and `Outside` effects.

---

## 4. `@strictness(...)` Rules & Diagnostics

`LilaStrictnessTracker` enforces progressive effect documentation without changing type-checking behavior:

| Strictness | Unannotated `fn` / `object` / `union` | Explicit `@sideEffects(Outside)` | Duplicate / Subsumed Entries | Exemptions (Missing Annotation) |
|---|---|---|---|---|
| `easy` | Allowed silently (defaults to `Outside`) | Allowed silently | Allowed silently (set union) | Everything |
| `moderate` | Warning listing actual effects used in body | Allowed silently | Warning | `where` helpers, single-expression `= expr` functions, methods of an annotated object/union, `synchronized object`, field-only objects / variant-only unions, `fn main()` |
| `laborious` | Error (must declare `@pure` or `@sideEffects(...)`) | Warning when body uses a strictly narrower set | Warning | `where` helpers, methods of an annotated object/union, `synchronized object`, field-only objects / variant-only unions, `fn main()` |

### Rules & Scope Details

- **Single-expression functions (`= expr`)**: Exempt in `moderate` to keep one-liners lightweight; required to be annotated in `laborious` so all non-helper module/object APIs are explicitly documented. (In both modes, an unannotated `= expr` function's type-level signature is still `@sideEffects(Outside)`.)
- **Object & Union Effect Diagnostics**:
  - When an `object` or `union` header carries an explicit `@pure` or `@sideEffects(...)`, its members are exempt from missing-annotation diagnostics.
  - When an `object` (other than `synchronized object`) or `union` has **no** header annotation and defines at least one executable member (`init`, `deinit`, method, or operator), `LilaStrictnessTracker` emits **one diagnostic for the whole object/union** summarizing the combined `usedEffects` and `violatesPurity` across its members.
  - Field-only `object`s and variant-only `union`s with no executable members are exempt.
  - `synchronized object` defaults to `@sideEffects(none)` and is exempt when unannotated.
- **Broad-umbrella warning in `laborious`**: Fires only on explicit `@sideEffects(Outside)` when `usedEffects` is a strict subset of `Outside` (including empty). Broad `@sideEffects(IO)` and `@sideEffects(Globals)` are not warned on, avoiding noise on general I/O or read-write global wrappers.
- **Local-only analysis (no whole-program inference)**: `usedEffects` for a body is computed strictly from direct operations in the body (global reads/writes) and the declared/effective signatures of direct callees (excluding direct self-recursive calls and forwarding unannotated `where` helper usage summaries so local helpers and recursion do not artificially widen suggestions to `Outside`).

### Diagnostic Templates & Actionable Suggestions

All effect lists in diagnostics are rendered using `SideEffectSet.canonicalString` and prefixed with `[missingSideEffects]`, `[broadSideEffects]`, or `[redundantSideEffects]`:

- **`moderate` — unannotated, uses specific external effects**:
  `warning: [missingSideEffects] 'logStatus' does not declare side effects (body uses IO.Console, Time); add '@sideEffects(IO.Console, Time)' or '@sideEffects(Outside)'`
- **`moderate` — unannotated, uses all `Outside` (e.g., calls another unannotated helper)**:
  `warning: [missingSideEffects] 'runPipeline' does not declare side effects (body uses Outside); add '@sideEffects(Outside)'`
- **`moderate` — unannotated, no external/global effects, mutates `self`/`mut` param or calls non-`@pure` `@sideEffects(none)` callee**:
  `warning: [missingSideEffects] 'sortInPlace' does not declare side effects (body uses no external effects); add '@sideEffects(none)'`
- **`moderate` — unannotated, satisfies full `@pure` rules**:
  `warning: [missingSideEffects] 'computeTax' does not declare side effects (satisfies purity requirements); add '@pure' to make it callable from pure functions, or '@sideEffects(none)' for an effect-free signature only`
- **`laborious` — unannotated**: Same exact body-analysis message as templates 1–4, promoted to `compile error: [missingSideEffects] ...`.
- **`laborious` — broad `@sideEffects(Outside)` when narrower**:
  - Narrower effects used: `warning: [broadSideEffects] 'syncUser' uses broad '@sideEffects(Outside)' (body uses IO.Network, Time); narrow to '@sideEffects(IO.Network, Time)'`
  - No external effects (non-pure): `warning: [broadSideEffects] 'resetCache' uses broad '@sideEffects(Outside)' (body uses no external effects); narrow to '@sideEffects(none)'`
  - Satisfies full `@pure` rules: `warning: [broadSideEffects] 'formatName' uses broad '@sideEffects(Outside)' (satisfies purity requirements); replace with '@pure' to make it callable from pure functions, or '@sideEffects(none)' for an effect-free signature only`
- **`moderate` / `laborious` — duplicate or subsumed effect entries**:
  - Duplicate: `warning: [redundantSideEffects] duplicate side effect 'Time' in '@sideEffects(...)'`
  - Subsumed child: `warning: [redundantSideEffects] redundant side effect 'IO' is already covered by 'Outside'`

---

## 5. Compile-Time Reflection (`ReflectSideEffect`)

`ReflectSideEffect` is a built-in prelude union replacing raw strings in all side-effect reflection APIs:

```lila
union ReflectSideEffect =
    | Pure
    | NoneEffect
    | Outside
    | IO
    | IOConsole
    | IOFileSystem
    | IONetwork
    | Environment
    | Time
    | Random
    | Globals
    | GlobalsRead
    | GlobalsWrite
```

- **Migrated reflection APIs**:
  - `reflect.sideEffects(target)` / `reflect.getFuncSideEffects(f)` / `reflect.getObjSideEffects(T)` / `reflect.callerSideEffects()` → `Array<ReflectSideEffect>`:
    - Returns `[ReflectSideEffect.Pure]` when the target is `@pure`.
    - Returns `[ReflectSideEffect.NoneEffect]` when non-`@pure` with empty effect set (`@sideEffects(none)`).
    - Otherwise returns the canonical collapsed variants matching `SideEffectSet.canonicalString` (e.g., `[ReflectSideEffect.Outside]`, `[ReflectSideEffect.IO, ReflectSideEffect.Time]`, `[ReflectSideEffect.Globals]`).
  - `reflect.hasSideEffect(target, effect: ReflectSideEffect)` → `Bool`:
    - `Pure` is true iff the target is `@pure`.
    - `NoneEffect` is true iff the target's effective effect set is empty (`@pure` or `@sideEffects(none)`).
    - `Outside` is satisfied by `Outside`; `IO` by `Outside` or `IO`; `IOConsole` / `IOFileSystem` / `IONetwork` by `Outside`, `IO`, or themselves; `Environment` / `Time` / `Random` by `Outside` or themselves; `Globals` by `Globals`; `GlobalsRead` / `GlobalsWrite` by `Globals` or themselves.
  - `reflect.callerPermitsSideEffect(effect: ReflectSideEffect)` → `Bool`:
    - `Pure` is always `true`.
    - `NoneEffect` is `true` iff the enclosing caller is not `@pure`.
    - All other variants check `!callerIsPure && callerEffects.permits(effect)`.
- **`std.threads.launch`**:
  - Signature: `public fn launch<R>(take comptime function: single const ptr @sideEffects(Outside) Invocation<R>) -> single const ptr LiThreadHandle<R>` (explicitly annotated `@sideEffects(none)` along with `join`).
  - `comptime` effect validation iterates `reflect.sideEffects(function)`:
    - Rejects `ReflectSideEffect.Globals`, `ReflectSideEffect.GlobalsRead`, and `ReflectSideEffect.GlobalsWrite` with `compileError`.
    - Checks `reflect.callerPermitsSideEffect(eff)` for every effect (`Pure` passes; `NoneEffect` fails in `@pure` callers; `Outside` effects require caller permission).
