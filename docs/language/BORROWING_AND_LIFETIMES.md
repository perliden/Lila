# Borrowing & Lifetimes

This document specifies LILA's scoped borrowing model: automatic read-only parameter borrows, explicit `view T` and `mut T` borrows, 2-level nested borrows, local composite views (`local struct` / `local object`), `@lifetime(...)` and two-component `@lifetime(copy source)` provenance, exclusivity, lexical borrow locks, and iterator provenance. For pointer taxonomy and `take`, see [POINTERS_AND_OWNERSHIP.md](POINTERS_AND_OWNERSHIP.md); for `<local? T>`, see [TYPESPECS_AND_GENERICS.md](TYPESPECS_AND_GENERICS.md).

---

## 1. Automatic vs. Explicit Borrows

- **Automatic read-only borrows on parameters:** Non-pointer copyable aggregates, buffers, strings, borrow-only values, and generic value parameters (`String`, `Array`, `FixedArray`, `Deque`, `Map`, `Set`, `struct`, non-synchronized `object`, `union`, and abstract `T`) are automatically read-only borrowed under the hood (zero copy, zero callee drop overhead). **Copyable `containsSync` struct/union carve-out:** despite being aggregates, Copyable containsSync structs/unions pass by **value copy** (field copies, each sync handle refcount-incremented) and are **never** auto-borrowed—this applies to concrete parameters, explicit generic `x: T` monomorphized with such a type, method/operator parameters, and unboxed closure `fn __call` receiver copies. A non-`take` parameter never consumes its argument: passing `take expr` to a non-`take` parameter is a compile-time error, fresh non-copyable rvalues remain caller-owned temporaries dropped at the end of the enclosing full expression (e.g. `inspect(Res())`), and generic `x: T` monomorphized to an ownership-bearing type stays read-only borrowed. **`!Copyable` containsSync** structs/unions cannot auto-borrow and cannot copy: passing one to a non-`take` value parameter (including explicit generic `x: T` instantiated with it) is a compile-time error—use `take` (`fn f(take x: MixedCtx)`), a fresh rvalue, or direct field access. Only explicit `take` parameters consume (`arr.add(take p)`, `channel.send(take value: T)`, `fn f(take x: T)`), and concrete `single (const | mut) ptr U` parameters must declare `take` (use `view U` to borrow). Scalars, copyable closures, `multiple const ptr`, `sync (const | mut) ptr`, Copyable sync-bearing composites, and value containers holding sync handles ($O(N)$ atomic refcount copy) pass by value.
- **Explicit `view T`:** Stack-scoped, deeply immutable, `Copyable`, `NoDeinit`, `!Escapable`, `!Frozen`, provided `!containsSync(T)`. Accepts ordinary values, `single (const | mut) ptr T`, `multiple const ptr T`, `link T` (inside `isolated object`), `mut T`, `view T`, and `isolated object`. Rejects `synchronized object` and any `T` with `containsSync(T)`—including sync handles, built-in containers holding them, containsSync `struct`/`local struct`/`union`, 2-level `view (single mut ptr AppContext)`, and generic `view T`/`mut T` instantiated with a sync-bearing type.
- **Explicit `mut T`:** Stack-scoped, exclusive read-write, `!Copyable`, `NoDeinit`, `!Escapable`, `!Frozen`, provided `!containsSync(T)`. Call sites write `mut <place>`. Rejects any `containsSync(T)` target (same unborrowability as `view T`). Values accessed through or containing `link T` always pass by reference (never copy-in/copy-out). Reading a `link T` field through `view T` or `mut T` downgrades to `view` (and read-locks a `mut T` root for the derived `view`'s scope).
- **Direct local borrow aliases:** `let v: view T := <place>`, `let m: mut T := mut <place>`, and `let m: mut T := arr.atMut(0)` hold lexical borrow locks for the remainder of the `let`'s block. `var` is forbidden on bare `view`/`mut` bindings.

### 2-Level Nested Borrows

`view/mut (single (const | mut) ptr U)`, `view/mut (multiple const ptr U)`, and `view/mut (link U)` (inside `isolated object`) are valid, disambiguated from `view (P) -> R` closures via `->` lookahead, and auto-dereference on member/method access.

- Traversing fields through `mut (single const ptr U)` or `mut (multiple const ptr U)` yields deeply immutable access; traversing fields through `mut (link U)` downgrades to `view`.
- **Whole-target assignment/rebinding:** A bare `mut T` binding (`mut` parameter, `let m: mut T := ...`, `for mut x in c`, or 2-level `mut (single (const | mut) ptr U)` / `mut (multiple const ptr U)` / `mut (link U)` slot) supports `x := rhs` as a write through the borrow. For scalars/structs this stores the new value into the borrowed place; for 2-level pointer/link slots it rebinds the slot's pointer handle (including `mut (single mut ptr U)`). Overwriting an owned pointee or slot drops the old value before storing the new one and checks drop-site `deinit` effects against `allowedEffects`. Whole-target assignment also enforces the universal escape guard so `rhs` cannot introduce provenance shorter-lived than the borrowed slot. Deep-immutability rules still apply to member access: `x.field := ...` through `mut (single const ptr U)` / `mut (multiple const ptr U)` remains rejected, and field mutation through `mut (link U)` downgrades to `view`.

```lila
@effects(Contained)
fn reset(x: mut Int) { x := 0 }

@effects(Contained)
fn replace(r: mut Res) { r := Res(id: 2) }   // drops old owned Res after RHS evaluation

fn main() {
    var n := 5
    reset(mut n)                             // n == 0

    var slot: single const ptr Data := Data(v: 1)
    {
        let m: mut (single const ptr Data) := mut slot
        m := Data(v: 2)                      // rebinds slot; old Data drops
        // m.v := 9                          // rejected: single const ptr pointee is deeply immutable
    }
}
```

---

## 2. Local Composite Views (`local struct` / `local object`)

Prefixing a composite declaration with `local` (`local object Slice<T>`, `local object MutSlice<T>`, `local object StringSlice`) permits `view`, `mut`, and other local composite fields. Type annotations write `local TypeName`.

- Non-local composites cannot hold unconditional local fields; they may accept local types only when declared with `<local? T>`.
- Copyability is orthogonal to locality: `local Slice<T>` (`view` + scalars) is `Copyable` within scope, while `local MutSlice<T>` (`mut` borrow) is `!Copyable`.
- `local (T1, T2)` is rejected; tuple locality is inferred structurally from element types (see [TUPLES.md](TUPLES.md)).
- Any `!Escapable` value cannot be stored in globals, non-local fields, escaping closures, or passed across `std.threads.launch`.
- **Borrow-only local partition with sync fields:** A `!Copyable` type `T` qualifies as a borrow-only mutable local eligible for auto-reborrow into non-take `<local? T>` parameters only when `!containsSync(T)` (in addition to `!Copyable & !Escapable & NoDeinit` with no owned/deinit/callable/channel fields). Consequently `local struct MutScopedCtx { win: local MutSlice<Int>; metrics: sync mut ptr Metrics }` cannot auto-reborrow into non-take parameters and must be passed with `take` (a whole-value move still keeps the backing borrow locks active until block exit).
- **Copyable local composites with sync fields:** `local struct ScopedCtx { data: local Slice<Int>; metrics: sync mut ptr Metrics }` is `Copyable`; passing it by value copies the `local Slice` together with its lexical Read-lock provenance and the copied sync handle, and it remains `!Escapable`. The copied handle allows monitor calls on the target, while the copied `local Slice`'s provenance follows existing local copy/return rules (the backing container stays read-locked for the enclosing scope; the copy cannot escape). `let` freezes the slots/composite value itself but reading the sync handle field yields an independent handle copy, so `scoped.metrics.increment()` remains permitted through `let` while reassigning `scoped.metrics := ...` requires `var`.

---

## 3. Declaration-Local `@lifetime(...)` Provenance

Functions and methods returning any `!Escapable` value declare provenance with `@lifetime(...)`:

- **Method defaults:** Non-mutating methods on `object`, `local object`, `isolated object`, and `union` default to `@lifetime(self)`; `mutating fn` methods default to `@lifetime(mut self)`. Returning a mutable local view requires `@lifetime(mut ...)` or `@lifetime(copy ...)` on a mutable local source.
- **ContainsSync union methods:** A non-mutating `fn` on a Copyable containsSync union passes `self` by **value copy**, not `view Self`. Returning a `!Escapable` borrow/local value derived from that copied `self`—including `@lifetime(self)`, `@lifetime(mut self)`, explicit `@lifetime(...)` annotations, or a `take fn` returning a borrow into consumed `self`—is a compile-time error. On a `!Copyable` containsSync union, calling user-declared non-consuming `fn` methods is rejected (no auto-borrow); use `take fn` (consuming self) or consuming `match take u`. Built-in tag metadata predicates (`Optional.{isSome,isNone}`, `Result.{isOk,isErr}`, and `std.channels` result-union tag predicates) and `match` on Copyable unions operate on copied values and remain permitted; `!Copyable` unions allow consuming `match take u` / fresh-rvalue `match makeState()`, but reject addressable read-only borrow match, exclusive reborrow match, and addressable borrow through pointers. `Optional.filter` and any Optional/Result callback slot forming `view T`/`mut T` of a containsSync payload are rejected, as are free `std.optional.isSome`/`isNone` helpers (which take `view Optional<T>`); consuming helpers (`map`, `unwrapOr`, `expect`, `ok`, `err`) work.
- **Free functions:** Must explicitly list every provenance parameter in `@lifetime(...)`, unless `@lifetime(immortal)` applies.
- **`@lifetime(immortal)`:** Valid only for read-only local views backed solely by empty views (`emptySlice<T>()`, `emptyStringSlice()`), string literals, immutable top-level `let` globals of `Frozen` type, or other `@lifetime(immortal)` calls. Forbidden on mutable local return types.
- **Multi-parameter union:** `@lifetime(a, b)` unions provenance from both parameters so the caller keeps both locked.
- **Generics (`<local? T>`):** A generic helper returning `<local? T>` that may be instantiated with mutable local types (e.g., `local MutSlice<Int>`) should declare `@lifetime(copy a, copy b)` rather than `@lifetime(a, b)`.

### Two-Component `@lifetime(copy source)` Provenance

Every local value tracks two provenance components:

1. **`inherited`:** Ancestor containers and outer intermediate mutable sources (locked under the result's required access mode and checked at return/assignment boundaries).
2. **`cursorLock`:** Co-existence locks on immediate mutable sources while both the source and derived borrow remain alive.

| Source | Result | `cursorLock` | `inherited` |
| :--- | :--- | :--- | :--- |
| Immutable | Read-only | None | Read locks |
| Immutable | Mutable | Compile error | — |
| Mutable | Read-only (e.g., `ms.slice(...)`, `ms.tryAt(...)`, `ms.iter()`) | Read lock on `source` | Read locks |
| Mutable | Mutable (e.g., `ms.mutSlice(...)`, `ms.atMut(...)`, `ms.iterMut()`) | Exclusive lock on `source` (skipped on self-narrowing `ms := ms.mutSlice(...)`) | Exclusive locks |

- **Single upward-transfer boundary:** Function `return` is the only upward-transfer boundary. Returning destroys function-local sources (releasing their `cursorLock`) while transferring `inherited` outward in full. Inside `@lifetime(copy source)`, every returned borrow must trace strictly to `source`'s local fields (or bare `source` itself)—never to owned/non-local fields of `source`.
- **Universal `self` / `mut` escape guard:** Outside `fn init(...)`, assigning into a field of `self` (`self.val := rhs`), a field of a `mut` parameter (`p.first := rhs`), or a whole bare `mut` target (`m := rhs`) is allowed only if every root in `rhs`'s provenance is already a subset of the destination's provenance (or immortal, such as `None`).

### Object Boundaries

- **`isolated object`:** Methods integrate with `@lifetime(...)`, placing Read (`@lifetime(self)`) or Exclusive (`@lifetime(mut self)`) locks on the receiver. `single const ptr` to `isolated object` allows non-mutating `@lifetime(self)` calls. Returning a borrow derived through internal `link T` from a `public` method is rejected (allowed inside `isolated` methods and `where` helpers).
- **`synchronized object`:** No method (`public` or `isolated`) may declare `@lifetime(...)` or return any `!Escapable` type, because monitor locks release on return.

---

## 4. Exclusivity & Lexical Borrow Locks

### Within-Call Exclusivity

A mutable access (`mut x`, `mutating fn` receiver, or `mut` argument) may not overlap any other access to the same variable or a path inside it: `arr.appendAll(arr)`, `box.appendFrom(box.items)`, and `merge(mut a, a)` are compile-time errors. Mutating methods check receiver vs. arguments against `self`. Within-tuple-literal exclusivity follows the same rule: `(arr.atMut(0), arr.atMut(1))` and `(arr.at(0), arr.atMut(0))` are rejected, while `(arr.at(0), arr.at(1))` and `(take self.a, take self.b)` are allowed.

### Lexical Borrow Locks

- **Read lock:** Permits concurrent reads and additional read-only views; rejects mutations, mutable views, and `take`.
- **Exclusive lock:** Rejects all direct reads, writes, borrows, and `take` on the locked root (access goes solely through the exclusive borrow or nested reborrows).
- **Moving a `!Copyable` `local` composite:** Moving a non-copyable local composite (e.g., `consume(take plan)`, `take plan |> batch.collect()`) keeps its lexical borrow lock on the backing container active until `plan`'s enclosing block exits (no NLL early unlock); upward return still requires `@lifetime(copy param)`.
- **Disjoint fields & sibling lock groups:** Distinct fields of a `local struct` (`pair.left` vs. `pair.right`) and bindings destructured from a local tuple (`let (var left, var right) := arr.splitAtMut(mid)`, `for mut (a, b) in pairs`, including nested `for mut ((a, b), c)`) form disjoint sibling lock groups that can be mutated and sub-split concurrently while keeping the backing root locked.
- **Mutable globals:**
  - Passing a mutable global as a read-only borrowed argument/receiver into a call with `Globals.Write`/`Globals`, or as a `mut` argument/receiver into any `Globals*` call, is rejected.
  - While a mutable `var` global holds an active Read lock, calls with `Globals.Write`/`Globals` fail (`Globals.Read`, `Outside`, `Pure`, `Contained` allowed).
  - While a mutable `var` global holds an Exclusive lock, all `Globals*` calls fail (`Outside`, `Pure`, `Contained` allowed).
- **Single lock root for `isolated object` / `link T`:** `self`'s isolation domain acts as one lock root: multiple `view` borrows in one call are allowed; one `mut` borrow in a `mutating fn` is allowed; `mut` + `mut` or `mut` + `view` from `self` in one call are rejected. Passing `link T` directly into an `isolated` method on `self` (`self.linkNodes(self.head, self.tail)`) is permitted.

---

## 5. Loops, Iterators & `deinit`-Before-Unlock

- **General `deinit`-before-unlock & early-exit invariant:** On every block exit—normal fallthrough, `break`, `continue`, `return`, `try` error propagation, or runtime trap/`panic`—active locals (including channel endpoints, `Invocation<R>`, `LiThreadHandle<R>`, and `deinit` values) run `deinit` in reverse declaration order strictly **before** lexical borrow locks or enclosing monitors release.
- **`for view item in c` / `for mut item in c`:** Require explicit conformance to `Contiguous<T>` / `MutContiguous<T>`. Place a Read / Exclusive lock on `c` and its root provenance. Inside `for view`, assigning `best := Some(item)` to an outer `var best: Optional<view T>` is permitted when `c` outlives `best`; inside `for mut`, outer-`var` assignment is rejected. Early provenanced `return` under `@lifetime(...)` is permitted.
- **`for [var] item in iter`:** Lowers over `match __it.next()` across all three payload categories:
  - Copyable read-only/escapable payloads (`SliceIter<T>`): allows `best := Some(item)` when backing storage outlives `best`.
  - Borrow-only mutable local payloads (`MutSliceIter<T>`): holds an Exclusive `cursorLock` on `__it` and rejects outer-`var` assignment while allowing provenanced early `return Some(item)`.
  - Ownership/`deinit`-bearing payloads (`Guard<view Int>`): runs `deinit` deterministically on normal exit, `continue`, `break`, or `return` strictly **before** borrow locks release.
- **Mutable global iteration:** `globalArr.iter()` requires `Globals.Read` and holds a Read lock; `globalArr.iterMut()` requires `Globals` and holds an Exclusive lock.
