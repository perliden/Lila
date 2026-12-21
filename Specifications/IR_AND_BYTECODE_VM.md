# Typed CFG IR, Register Bytecode, and Unified VM

This document describes LILA's intermediate representation (`LilaIR`), in-memory register bytecode (`LilaBytecode`), and unified virtual machine (`LilaVM`), which executes both compile-time (`comptime`) code and ordinary runtime LILA programs under two execution modes.

The design also serves as the foundation for future native backends: **C transpilation** (first) and **LLVM IR code generation** (later).

---

## 1. Overview & Compilation Pipeline

Previously, LILA used two separate tree-walking interpreters (`LilaComptimeEvaluator` and `LilaInterpreter`) that walked the AST directly and looked up variables, fields, and functions by string name at runtime. Both legacy tree-walking evaluators and the migration `--backend=tree-walk` / `LilaExecutionBackend` toggle have now been retired.

In the unified architecture, all compile-time and runtime execution runs exclusively through **one IR (`LilaIR`), one bytecode format (`LilaBytecode`), and one VM (`LilaVM`)**:

```text
LILA Source Code
       │
       ▼
  LilaParser            (tokens & surface syntax -> AST)
       │
       ▼
  LilaModuleSystem      (resolves modules, imports, `open`, visibility)
       │
       ▼
  LilaTypeChecker       (types, generics/monomorphization, effects, pointers,
       │                 isolation, `where` inference, deadlock checks)
       ▼
  LilaIRLowerer         (checked AST -> typed CFG IR: LilaIR)
       │
       ├──► Comptime Pass: LilaBytecodeCompiler -> LilaVM (.comptime mode)
       │         - Evaluates `comptime { ... }` & folds `comptime <expr>`
       │         - Runs `reflect.*` & `compileError`
       │         - Produces constant AST nodes for runtime compilation
       │
       ▼
  LilaBytecodeCompiler  (LilaIR -> flat in-memory LilaBytecode)
       │
       ├──► Today:  LilaVM (.runtime mode) — executes bytecode
       ├──► Next:   C Transpiler (consumes LilaIR directly)
       └──► Later:  LLVM Backend (consumes LilaIR directly)
```

---

## 2. Plain-English Concept Guide

If you have not worked with compiler IRs or bytecode VMs before, here is what each piece means and why it exists.

### 2.1 What is an IR (Intermediate Representation)?

An **AST** (Abstract Syntax Tree) represents how code was *written* (nested expressions, `if/else` trees, `for` loops, `match` arms, variable names). That is convenient for parsing and type checking, but awkward for fast execution or generating C/LLVM machine code.

An **IR** is a simplified, unambiguous representation of what the program *does*:
- Instead of deeply nested expressions like `(a + b) * (c + 1)`, every intermediate result is placed into a numbered temporary slot:
  ```text
  %r2 = add %r0, %r1
  %r3 = add %r1, 1
  %r4 = mul %r2, %r3
  ```
- Instead of searching hash tables by name (`"count"`, `"Point.x"`), every variable, field, struct, union variant, and function has a fixed integer index (`%r0`, `field #0`, `func #3`).

### 2.2 What is a CFG and a Basic Block?

**CFG** stands for **Control Flow Graph**. Instead of nested `if`, `while`, `for`, and `match` statements, a function's body is broken into flat chunks called **basic blocks**:

- A **basic block** is a straight-line sequence of instructions with:
  1. **One entry point** at the top (no jumping into the middle of a block).
  2. **No branches inside it** — every instruction runs top-to-bottom.
  3. **One terminator** at the very end that decides where to go next (`jump`, `branch`, `switchTag`, or `return`).

For example, this LILA code:
```lila
if x > 0 {
    return 10
} else {
    return 20
}
```
becomes three basic blocks:
```text
bb0 (entry):
    %r1 = load_const 0
    %r2 = gt %r0, %r1
    branch %r2 -> bb1, bb2

bb1 (then):
    %r3 = load_const 10
    return %r3

bb2 (else):
    %r4 = load_const 20
    return %r4
```
Why does this help? Both a **C transpiler** (emitting labels + `goto` or structured blocks) and **LLVM** (which natively uses basic blocks and terminators) speak this exact model.

### 2.3 Register VM vs. Stack VM

Virtual machines generally come in two styles:
- **Stack VM** (like the JVM or Python): operations pop operands from an implicit operand stack and push results back (`push a`, `push b`, `add`). Short instructions, but C/LLVM code generators have to reconstruct variable slots from stack operations.
- **Register VM** (like Lua, Dalvik, and LILA's `LilaVM`): each function call allocates a fixed array of **virtual registers** (`%r0`, `%r1`, `%r2`, ...) holding local variables and temporaries. Instructions name their source and destination registers explicitly (`add %dst, %lhs, %rhs`).

A register VM needs fewer instructions, makes data flow obvious, and maps directly to C local variables (`T r0; T r1; ...`) and LLVM registers.

### 2.4 What is Lowering?

**Lowering** is translating high-level language constructs into simpler IR building blocks:
- `for i in 1..10` becomes an integer counter, a `<=` guard, a loop block, an `==` exit check, and an increment.
- `match` becomes reading the union's integer `tag`, branching with `switchTag`, and extracting payload fields by index.
- `try expr` becomes checking whether a `Result` tag is `Ok` (extract value and continue) or `Err` (clean up local scopes and return the `Err`).
- Object method calls become regular function calls with an explicit `self` first argument.

### 2.5 Explicit Ownership, Move Flags, and Drops

LILA has deterministic cleanup (`deinit` on `struct`/`object`, freeing `single ptr` boxes at scope end, cleaning temporaries at statement end) and ownership transfer (`takes`).

Instead of making the VM guess which variables exist or need cleanup at runtime, the **IR lowerer** emits explicit instructions:
- **Move flags**: When a variable can be moved with `takes` (or reassigned after being moved), the lowerer reserves a boolean move-flag register (`%f0`). `takes x` checks `%f0`, reads `x`, and marks `%f0 = true` (moved). Reassigning `x` clears `%f0 = false` (live).
- **`drop_if_live %x, %f0`**: At scope exit (or `return` / `try` unwind), the lowerer emits explicit cleanup instructions in reverse declaration order. Types that don't need cleanup (like `Int` or `Bool`) emit zero cleanup instructions.
- **Statement temporaries**: Temporary values created mid-expression (e.g., `touch(Resource(id: 88))`) are tracked by the lowerer and explicitly dropped at the end of the statement (or on `try` early return).

This makes C and LLVM code generation much simpler later because all lifetime/drop logic is already solved in `LilaIR`.

### 2.6 In-Place Mutable References (`Ref`)

In LILA, `mut` arguments (e.g. `bump(mut box.inner.count)`), `mutating fn` receivers, and member assignments (`a.b.c := 1`) mutate data *in place*.

Rather than evaluating a copy, passing it to a function, and copying it back with fragile string paths, `LilaIR` has a first-class **`Ref`** value (a typed pointer/reference to a storage location):
- `ref_local %r` — reference to a local register
- `ref_global %g` — reference to a global slot
- `ref_cell %c` — reference to a closure capture cell
- `ref_pointer %p` — reference into a mutable heap pointer box (`single mut ptr` / `multiple mut ptr` / `local mut ptr`)
- `ref_field %ref, #idx` — step into field `#idx` of a struct/object/synchronized-object reference (or auto-follow a mutable pointer field for shallow mutability)

When a `mutating` method or `local mut ptr` parameter receives a `Ref`, mutations happen directly at the target location. In C, a `Ref<T>` is simply `T*`.

### 2.7 Closures & Capture Cells (Fat Function Values)

In LILA, nested functions can read and mutate outer local variables from enclosing scopes (and even outlive the loop iteration or function that created them).

To support this cleanly in a register VM (and later in C):
1. **Capture Analysis**: Before lowering a function, the compiler scans any nested `fn` inside it to find which outer locals are referenced by inner functions.
2. **Capture Cells (Upvalues)**: Any outer local that is captured is stored in a small heap-allocated box called a **capture cell** (`alloc_cell`, `load_cell`, `store_cell`). Both the outer function and the inner function read/write through the same cell, so mutations are shared and the variable stays alive if the nested function escapes.
3. **Fat Function Values**: Every function value in the VM (and C) is a pair `(funcID, captures[])`. Top-level and non-capturing functions simply have an empty capture array (`captures = []`, or `env = NULL` in C).

### 2.8 One VM, Two Execution Modes

The same `LilaBytecode` and `LilaVM` run in two modes:
- **`.comptime` mode**: Runs synchronously inside the compiler. Enforces a step budget (`100,000` steps) and call depth limit (`128`), enables `reflect.*` and `compileError`, lazily evaluates immutable globals, and blocks runtime-only operations (`print`, pointers, `LiThreads`, `synchronized object`).
- **`.runtime` mode**: Runs asynchronously (compatible with Swift `Task` and `LiThreads`), supports `print`/`println`, heap pointers, `invocation`, `LiThreads.launch`/`join`, and `synchronized object` monitors, and rejects compile-time-only instructions.

---

## 3. `LilaIR` Architecture (`Sources/LilaCompiler/LilaIR.swift`)

### 3.1 Module & Layout Tables

An `IRModule` contains everything needed to run or transpile a program:

| Component | Description |
| --- | --- |
| `structs: [IRStructLayout]` | Ordered fields, optional `deinitFunc`, precomputed `needsDrop` flag |
| `objects: [IRObjectLayout]` | `isSynchronized`, ordered fields (mutability/visibility), `initFunc`, `deinitFunc`, method map, `needsDrop` |
| `unions: [IRUnionLayout]` | Ordered variants with ordered payload fields, `needsDrop` |
| `globals: [IRGlobal]` | Global slot ID, name, `isMutable`, initializer function ID |
| `functions: [IRFunction]` | All lowered functions, object `init`/`deinit`/methods, struct `deinit`, and hoisted nested closures |
| `mainFuncID: IRFuncID?` | Entry point (`main`), if present |
| `globalInitOrder: [IRGlobalID]` | Top-level initialization order |

`IRLayoutTable` is the single layout/drop/type-query surface for backends: it resolves nominal `LilaType`s to `IRType` IDs via `LilaType.mangledName` (no `LilaTypeChecker` call), exposes `typeNeedsDrop(IRType)`, `isBorrowedValueType(IRType)`, `containsLinkPointer(IRType)` / `requiresReferencePass(LilaType)`, and deterministic `orderedMethods` accessors on object/union layouts. Object/struct `deinitFunc` slots point to lowered IR functions whose `self` parameter uses a mutable reference for value types and a by-value monitor handle for synchronized objects. Monitor enter/exit is explicit via `lockMonitor`/`unlockMonitor`; `IRVerifier` enforces LIFO balance.

### 3.2 `IRType`

Every register in `IRFunction.locals` has a static `IRType`:
- Primitives: `int8`, `int16`, `int32`, `int64`, `uint8`, `uint16`, `uint32`, `uint64`, `float32`, `float64`, `string`, `bool`, `void`
- Aggregates: `structType(IRTypeID)`, `objectType(IRTypeID)`, `syncObjectType(IRTypeID)`, `unionType(IRTypeID)`, `buffer(IRType)`
- References & Memory: `pointer(LilaPointerKind, IRType)`, `ref(IRType)`, `captureCell(IRType)`
- Callables & Concurrency: `function`, `invocation`, `threadHandle`, `channelHandle(IRType)`
- Compile-time Only: `reflectDescriptor(LilaReflectType)`, `invocationInfo`
- Fallback: `any` (comptime/generic fallback and some pre-backend erasure sites; not a complete runtime representation)

Every `IRParam` carries a lowered `IRType`, an `IRParamPassMode` (`byValue`, `borrowReadOnly`, `borrowMutable`, `ownedTransfer`, `sharedPointer`), and `requiresReference`. The latter is true whenever a parameter's type transitively contains a cyclic `link T` (`multiple mut ptr T`) graph, preserving LILA's rule that cyclic `mut T` values are passed by reference rather than copy-in/copy-out.

### 3.3 Instructions & Terminators

Key instruction groups in `IRInst`:
- **Constants & Data Movement**: `loadConst`, `copy`, `numericConvert`
- **Arithmetic & Logic**: `unary` (`negate`, `not`, `bitNot`), `binary` (`+`, `-`, `*`, `/`, `++`, `==`, `!=`, `<`, `<=`, `>`, `>=`)
- **Globals**: `loadGlobal`, `storeGlobal`, `takeGlobal`, `markGlobalMoved`
- **Closures**: `allocCell`, `loadCell`, `storeCell`, `makeClosure`, `loadCapture`
- **Aggregates**: `constructStruct`, `constructObject`, `constructSyncObject`, `constructUnion`, `constructBuffer`, `getField`, `getUnionTag`, `getUnionField`
- **Mutable References**: `refLocal`, `refGlobal`, `refCell`, `refPointer`, `refField`, `loadRef`, `storeRef`, `swapRef`, `makeLocalPtrFromRef`
- **Pointers**: `allocPointer`, `convertPointer`, `derefPointer`
- **Ownership & Cleanup**: `initMoveFlag`, `markMoved`, `markLive`, `checkNotMoved`, `dropValue`, `dropIfLive`, `pushDropGuard`, `popDropGuard`, `pushRegion`, `popRegion`
- **Calls & Concurrency**: `callDirect`, `callIndirect`, `lockMonitor`, `unlockMonitor`, `createInvocation`, `intrinsic(dst:op:typeArgs:args:)` (exhaustive `IRIntrinsic` enum covering buffer, string, math, PRNG, I/O, filesystem, environment, time/random, debug, invocation/thread, and channel families)
- **Comptime Only**: `compileError`, `reflect`, `reflectMethod`

Block terminators (`IRTerminator`):
- `jump(IRBlockID)`
- `branch(cond: IRReg, thenBlock: IRBlockID, elseBlock: IRBlockID)`
- `switchTag(tagReg: IRReg, cases: [IRSwitchCase], defaultBlock: IRBlockID)`
- `returnValue(IRReg?)`
- `unreachable`

### 3.4 Backend Boundary Contract & Known Gaps

For a C/native backend, `IRModule` + `IRLayoutTable` are self-contained at the value/operation level: no `LilaTypeEnv`, AST node, or incremental checker state is needed to interpret layouts, drops, monitors, or calls. `IRType` query helpers and deterministic `orderedMethods` are provided on the layout table, and intrinsic scalar signatures/result shapes live in `LilaIntrinsicMetadata.swift`.

Remaining pre-backend gaps (tracked in `docs/CODE_HEALTH.md`) include: AST/checker value types (`LilaType`, `LilaEffectSet`, `LilaAnnotations`, `LilaParam`, `InvocationDescriptor`) embedded as metadata; erasure of signatures on `IRType.function`/`.invocation`/`.threadHandle` and fallback `.any` sites; lack of explicit byte sizes/alignments/tag encoding, buffer/channel/closure layout records, and global destructor/moved-state metadata; synthesized union drop rules (unions have no `deinitFunc`); and trap-path monitor cleanup that relies on VM frame tracking rather than explicit IR unlock edges.

---

## 4. Lowering Rules (`Sources/LilaCompiler/LilaIRLowerer.swift`)

### 4.1 Deterministic Cleanup Order
1. **Scope exit**: Variables declared in a lexical block are cleaned up in **reverse declaration order** (LIFO) using `dropIfLive` (for move-tracked variables) or `dropValue` (when non-movable and `needsDrop`).
2. **Statement temporaries**: Non-addressable intermediate values (such as temporary `Resource(...)` arguments passed to `local ptr` parameters or discarded expression statements) are registered during expression lowering and dropped in reverse creation order at the end of the statement.
3. **Reassignment overwrite**: In `x := expr`, `expr` is evaluated and statement temporaries are flushed *before* the previous live value of `x` is dropped and replaced.
4. **`deinit` execution**: When dropping a `struct` or `object` with `deinit`, the VM invokes its `deinit` function with a mutable `Ref` to the value first, and then drops its fields in reverse declaration order.
5. **Early `return` and `try` unwinding**: Before executing `returnValue` on a `return` statement or the `Err` branch of `try`, the lowerer emits drops for any partially evaluated temporaries and all enclosing scopes inside the current function in reverse order, skipping any held value being returned.

### 4.2 `synchronized object` Locking
For any call to a `synchronized object` method:
1. Evaluate the receiver expression and all argument expressions left-to-right **before** locking.
2. Emit `lockMonitor(syncObj)`.
3. Execute the method call (or `init` body).
4. Emit `unlockMonitor(syncObj)` on normal completion *and* on any `try`-unwind edge before returning. Additionally, each VM call frame tracks held monitors so that even if a runtime error or trap occurs, all monitors acquired by that frame are unlocked during unwinding.

### 4.3 `invocation` and `takes` Evaluation Order
For `invocation f(args...)`:
1. Evaluate all argument expressions left-to-right (creating heap boxes for persistent pointer params if needed).
2. If an argument expression fails or unwinds via `try`, earlier newly allocated non-moved arguments are dropped in reverse order.
3. Only after all arguments succeed are the `movedVars` marked moved (`markMoved`), followed by `createInvocation`.

---

## 5. Register Bytecode (`Sources/LilaCompiler/LilaBytecode.swift`)

`LilaBytecodeCompiler` compiles each `IRFunction` into a `BytecodeFunction` containing a flat `[BytecodeOp]` array:
- Basic blocks are laid out sequentially (`bb0`, `bb1`, ...).
- Each block's starting instruction index (`pc`) is recorded, and `jump` / `branch` / `switchTag` targets are patched to integer PCs.
- Redundant `jump` instructions targeting the immediately following block (`pc + 1`) are omitted.
- Constants (`IRConst`: signed/unsigned integers, floats, `String`, `Bool`, `Void`, `uninitialized`, and comptime `invocationInfo`) are stored inline or in a per-module constant pool.
- Bytecode lives **in-memory only** for now (no on-disk `.lilac` serialization format yet).

---

## 6. Unified VM (`Sources/LilaCompiler/LilaVM.swift`)

`LilaVM` uses a single synchronous inner loop `runUntilSuspend()` so there is zero duplicated opcode logic between `.comptime` and `.runtime`:

| Capability / Behavior | `.comptime` Mode | `.runtime` Mode |
| --- | --- | --- |
| Entry wrapper | `runSync(...)` (throws on any suspension) | `runAsync(...)` (awaits suspensions) |
| Step & depth bounds | `100,000` steps, `128` call depth | Unbounded (cooperative Swift `Task.yield()` every 256 steps) |
| Globals | Lazy init on first read of immutable globals (cycle-checked); mutable globals rejected | Eagerly initialized at program startup before `main()` |
| `reflect.*` & `compileError` | Executed via `ComptimeVMHost` | Rejected (never present after comptime folding) |
| `print` / `println` | Rejected (`comptimeUnsupportedOperation`) | Dispatched to `outputHandler` |
| Pointers & `takes` | Rejected (`comptimeUnsupportedOperation`) | Full heap-box & `Ref` execution |
| `invocation` & `LiThreads` | Rejected (`comptimeUnsupportedOperation`) | Spawns detached Swift `Task` running `LilaVM` on shared `BytecodeModule` |
| `synchronized object` | Rejected (`comptimeUnsupportedOperation`) | Async FIFO `LilaReentrantMonitor` |

### `deinit` Execution Inside the VM
Because a `deinit` body is itself compiled to `BytecodeOp`s (and in `.runtime` mode can call functions, `print`, or yield), `dropValue` does not re-enter Swift recursion blindly: when dropping a value that has a `deinitFunc`, the VM executes the `deinit` frame and then drops the fields in reverse order using the same VM frame machinery.

---

## 7. Path to C Transpilation and LLVM

Because `LilaIR` is already typed, monomorphized, index-addressed, and explicit about ownership and captures, lowering it to C (first) and LLVM IR (later) maps almost 1:1:

| `LilaIR` Concept | Future C Transpiler | Future LLVM Backend |
| --- | --- | --- |
| `IRStructLayout` / `IRObjectLayout` | `struct Foo { ... };` | `%Foo = type { ... }` |
| `IRUnionLayout` | Tagged `struct { int tag; union { ... }; };` | `{ i32, [N x i8] }` |
| `IRBasicBlock` + `IRTerminator` | Labels + `goto` / `if (...) goto` / `switch` | `BasicBlock` + `br` / `switch` |
| `IRFunction.locals` (`%rN`) | Local C variables `T rN;` at function top | `alloca` + `mem2reg` / SSA values |
| `IRType.ref(T)` | `T*` pointer | `ptr` |
| `IRType.captureCell(T)` | Heap struct `{ T val; }` | Heap `malloc` + `ptr` |
| `closure` `(funcID, captures)` | `struct { Ret (*fn)(void*, ...); void* env; }` | `{ ptr, ptr }` |
| `dropValue` / `dropIfLive` | Calls to generated `Foo_drop(&rN)` | Calls to `@Foo_drop(ptr %rN)` |
| `lockMonitor` / `unlockMonitor` | `lila_monitor_lock(obj)` / `_unlock(obj)` | Runtime calls `@lila_monitor_lock` |

---

## 8. CLI & REPL Integration

- **CLI**:
  - `lila run [--strictness=easy|moderate|laborious] <files...>` — compiles and executes the program on `LilaVM`.
  - `lila check [--strictness=easy|moderate|laborious] <files...>` — runs parsing, module resolution, type checking, strictness checking, and `LilaVM` comptime evaluation without running `main()`.
  - `lila dump-ir [--bytecode] <files...>` — prints the lowered `LilaIR` (and disassembled `LilaBytecode` with `--bytecode`) after type checking and comptime folding.
- **REPL (`runInteractive`)**:
  - Each REPL input compiles incrementally into the session's `LilaREPLSession` / `LilaVMReplState` (appending new types, globals, functions, and a turn-entry function onto the existing `IRModule` and `BytecodeModule`).
  - Before executing a turn, the VM snapshots `IRModule`, `BytecodeModule`, and global storage; if a runtime error occurs, all three are rolled back cleanly alongside `LilaTypeEnv`.
