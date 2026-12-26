# Scoped Fork-Join (`std.parallel.scopedJoin2`–`4` and `scopedRun2`–`4`)

Status: implemented standalone feature specification (builds on `std.parallel` Core, Layers 1–2, and invocation local-capture provenance).

## Public API

`@sideEffects(Contained)` APIs in `std.parallel`:

- `scopedJoin2<R1, R2>` through `scopedJoin4<R1, R2, R3, R4>`: take `take comptime` `@sideEffects(Contained) Invocation<Ri>` branches, return `(R1, ...)`. Every `Ri` must be non-`Void` and `Escapable`.
- `scopedRun2` through `scopedRun4`: take `take comptime` `@sideEffects(Contained) Invocation<Void>` branches, return `Void`.

The two families exist because LILA tuples cannot contain `Void` and LILA has no function overloading.

## Clarified rules

1. **Scoped captures:** Captured invocation arguments may recursively contain scoped-borrow provenance (`view T`, `mut T`, local slices, and local composites containing these). Other captures remain restricted. Return types use the exact `Escapable` rule (`!reflect.isLocal(Ri)`), and must not be `Void` for `scopedJoin*`.
2. **Isolated objects:** A `view`/`mut` of a distinct isolated object is allowed as one sealed lock root; its confined internal `link` graph is not treated as an escaped link capture. Standalone or exposed `link` captures remain rejected. `sync` pointers, nested task/invocation/thread/channel handles, capturing closures, and ambient transitive `deinit` effects remain rejected.
3. **No handle allocations:** The API introduces no public scoped-handle or result allocation; it reuses the existing worker-pool bookkeeping (which still allocates runner task records). Literal zero heap allocation is not required.
4. **Trap execution semantics:** All branches before the first trapped branch complete. Branches after it may either complete or be cancelled depending on scheduling; their effects are unspecified. Safety (no worker outlives a borrow), deterministic cleanup, and first trapped branch left-to-right trap priority are guaranteed.
5. **Examples:** Disjoint `splitAtMut` halves are bound with `let (var left, var right) := ...`. A borrowed view and ownership transfer of the same payload are never combined in one call; examples use distinct values or an owned copy.

## Execution and safety

- Submit branches `0 ..< k - 1` via the bounded pool; run branch `k - 1` inline under trap capture.
- Wait for every running branch. If an earlier branch trapped, cancel only later queued branches. Resolve the first trapped branch left-to-right, drop successful results in reverse order, and re-raise its original trap.
- Nested scoped calls and bounded-queue inline fallback remain deadlock-free.
- Works under `@sideEffects(Contained)`, permitted `@sideEffects(Pure)` local/read-only cases, `synchronized object` methods, and `comptime` with synchronous left-to-right fallback. Pure-Read Conditions reject these calls through existing rules.
- Sibling captures preserve field-path-disjoint locks for both inline and pre-bound invocations; overlapping root borrows are rejected.

## Verification

- Test disjoint mutable recursion, shared reads in Pure functions, distinct local mutation, pre-bound invocations, unconditional join and trap priority/cleanup, monitor and comptime calls.
- Test rejection of overlapping borrows, Pure parameter mutation, forbidden return/capture types, ambient deinit, isolated links, and Pure-Read Conditions.
- Update `LANGUAGE_REFERENCE.md`, `docs/language/PARALLEL.md`, and `docs/language/STANDARD_LIBRARY.md`; add `Reports/scoped_fork_join_2026-12-26.md`.
