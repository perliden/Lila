# LILA – New Roadmap Backlog

The previous roadmap is implemented, except for manual locking. The tree-walking interpreter is also being retired, as LilaVM and the bytecode system are now working.

The following is the updated backlog, grouped into five categories. The ordering is organizational, not a priority ranking.

## 1. Language features and safety

- **1a.** Basic contracts
- **1b.** Annotating unverified data – taint tracking for data originating from external input.
- **1c.** Isolated objects
- **1d.** Runtime checks for multiple writable pointers.
- **1e.** Macros – compile-time code generation and syntactic abstractions. Particularly important for supporting backend-specific implementations in the standard library and making C transpilation practical.

## 2. Concurrency and parallel computing

- **2a.** `Send()` – safe transfer of values between LiThreads.
- **2b.** Lightweight background execution – `backgroundExecute()` using a shared worker pool to parallelize computations without creating new LiThreads.
- **2c.** Manual locking – the remaining feature from the previous roadmap.

## 3. Compiler and code generation

- **3a.** Transpilation to C.
- **3b.** Machine-code generation using LLVM.
- **3c.** Incremental compilation and caching intermediate compilation steps. See `docs/COMPILER_PERFORMANCE_PLAN.md` for the detailed compiler performance plan.

## 4. Standard library and developer experience

- **4a.** Expanded standard library, with support for different execution backends (LilaVM, C and eventually LLVM).
- **4b.** Reworked `print()` function, potentially using macros for flexible argument handling and formatting.
- **4c.** Better compiler help messages.
- **4d.** `debug.print`.

## 5. Code quality and maintenance

- **5a.** Comprehensive Antigravity codebase audit:
  - Review architecture and implementation.
  - Identify bugs and potential problems.
  - Identify unnecessary complexity and duplicated code.
  - Clean up and refactor where appropriate.
  - Fix identified issues.
  - Verify that existing functionality continues working.

Total: 17 items, counting the Antigravity audit as one item.

One important architectural consideration: macros should be designed with multiple compilation backends in mind from the beginning. They will be particularly valuable for allowing the standard library to select or generate appropriate implementations for LilaVM versus C without exposing those differences to ordinary LILA programs.
