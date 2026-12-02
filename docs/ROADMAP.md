# Complete LILA Roadmap — Version 1

> [!NOTE]
> This is a **preliminary** reference listing planned LILA language additions and their approximate implementation order. Specific details and ordering may evolve over time.
>
> **Execution Backend Note:** LILA has transitioned to the `LilaIR` / `LilaBytecode` / `LilaVM` pipeline as its sole execution backend (with the legacy tree-walking interpreter retired), laying the foundation for future C transpilation and LLVM backends.

---

## Part I — Language Foundations

### 1. Basic language features
- Generics
- Typespec
- Unions
- Pattern matching
- Exhaustiveness checking

### 2. Side effects
- `@sideEffects(none)` by default
- Effect annotations and validation
- `mutates`
- Object and method effect restrictions

### 3. Memory and pointers
- Pointer categories
- `takes`
- Deterministic cleanup
- Local GC
- Shared pointers
- Lifetime and access rules
- Local multiple pointers in functions
- Views

### 4. Object isolation
- Isolated fields
- Isolation propagation
- Pointer restrictions
- Function parameter and return restrictions

### 5. Defer
- Deferred function invocations
- Unevaluated arguments
- Integration with `takes` and cleanup
- Support for future `LiThread` launching

### 6. Comptime
- Compile-time execution
- Compile-time parameters
- Restrictions and evaluation
- Resource limits
- Side-effect-free by default

### 7. Comptime reflection
- Function and object metadata
- `args`
- `isSynchronized`
- `getFuncSideEffects`
- `getObjSideEffects`

### 8. Basic standard library
- Print
- Array
- Basic collection operations
- Result/error handling

---

## Part II — Concurrency

### 9. LiThreads
- Thread creation and launching
- Thread-specific heaps and GC
- Thread termination
- Sendability
- Thread restrictions
- `LiThread.launch(defer ...)`
- `backgroundExecute(defer ...)`

### 10. Synchronized objects
- Implicit shared/global placement
- Implicit mutex protection
- Isolated mutable state
- Restrictions on public mutable fields
- Interaction restrictions

### 11. Manual locking
- `@manualLocking`
- `LockStore`
- `withLock`
- All-or-nothing locking
- Nested-locking restrictions
