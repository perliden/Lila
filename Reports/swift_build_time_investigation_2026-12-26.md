# Swift Build-Time Investigation (2026-12-26)

Prompt archive: `Prompts/swift_build_time_optimizations_2026-12-26.md`.

Related prior report: `Reports/test_suite_build_time_2026-12-25.md` (which
focused on test *execution* time and incremental compiler rebuilds on a 12-core
host; this report investigates the **131.48 s clean Swift source build**).

## Headline Result

Clean `swift build --build-tests` time dropped from **131.48 s**
(post-resolve **132.74 s**) down to **60.14 s** (**−71.34 s / −54.3%**, **563 → 93 tasks**)
and no-op builds dropped from **6.79 s → 1.29 s** (**−81.0%**) with two safe
changes implemented (0 warnings, all 1,012 debug tests passing):

1. **Remove the unused `swift-parsing` dependency** (**−69.85 s / −53.1%**
   clean in isolation, 563 → 93 build tasks, 0 external repos).
2. **Split `Sources/LilaCompiler/LilaCacheDTOs.swift` (8,298 LOC, 30 MB `.o`)**
   into 8 domain files so a single-core compile does not stall the other cores.
3. ~~**Link with the toolchain-bundled `ld.lld`** (`-use-ld=lld`)~~ — **reverted**:
   built cleanly in **54.34 s** (53.40 s SwiftPM, 0 warnings), but caused an
   immediate runtime `SIGSEGV` under Swift 6.4.4 `swiftbuild` on Linux (see
   Negative Findings and Implementation sections below).

---

## Environment & Codebase

Measured on Ubuntu 24.04.5 LTS (`x86_64`), **4 vCPUs** (Intel Xeon Platinum
8581C @ 2.10 GHz), **15 GiB RAM**, **Swift 6.4.4** (`swift-6.4.4-RELEASE`),
debug (`-Onone`), default `--build-system swiftbuild`.

| Target | Swift files | Lines of code |
|---|---:|---:|
| `LilaCompiler` | 118 | 122,221 |
| `LilaCLI` | 1 | 416 |
| `LilaBench` | 1 | 803 |
| `LilaCompilerTests` | 76 | 55,671 |
| **Total** | **196** | **179,111** |

Note: No compiler source files were modified in the repository; all ablation
and structural experiments were run in isolated scratch copies.

---

## Clean-Build Breakdown

### 1. External dependency chain dominates (~70 s / 53%)

Baseline `swift build --build-tests`:

- Cold clean build (`swiftbuild`): **131.48 s** (14.43 s fetching/resolving 5
  external repositories + 117.05 s building **563 tasks**; 0 warnings).
- Post-resolve clean build: **132.74 s** (`swiftbuild`) / **141.37 s**
  (`native`).
- No-op incremental build: **6.79 s** (`swiftbuild`) / **1.74 s** (`native`).

`Package.swift` declares `swift-parsing` (`0.15.2`), which transitively pulls
in `swift-case-paths` (`1.10.0`), `swift-issue-reporting` (`2.1.2`),
`xctest-dynamic-overlay` (`1.13.1`), and **`swift-syntax` (`604.0.0`)**. Even
though `--enable-experimental-prebuilts` is enabled by default in Swift 6.4.4,
`.build/prebuilts/swift-syntax/604.0.0/` is empty on this Linux environment, so
SwiftPM compiles ~18 `SwiftSyntax*` + `CasePathsMacros` targets from source
(470 of the 563 build tasks).

An audit of `import Parsing` across the repository shows:

- Only 5 files import `Parsing`:
  - `Sources/LilaCompiler/LilaParser.swift`
  - `Sources/LilaCompiler/LilaParser/TypespecAndGenericParsers.swift`
  - `Sources/LilaCompiler/LilaParser/StatementAndDeclParsers.swift`
  - `Sources/LilaCompiler/LilaParser/ExpressionParsers.swift`
  - `Sources/LilaCompiler/LilaParser/LexiconAndPrimitives.swift`
- **Zero** `swift-parsing` combinators, printers, case paths, or macros are
  used. The codebase uses only the 4-line `Parser` protocol across 60 parser
  structs (`TypespecAndGenericParsers.swift`: 5, `StatementAndDeclParsers.swift`:
  27, `ExpressionParsers.swift`: 10, `LexiconAndPrimitives.swift`: 18). Only
  `ExpressionParser` is `public`, and `Tests/` has no references to `Parsing`
  or `ExpressionParser`.

Replacing `import Parsing` with a local protocol in `LilaParser.swift`:

```swift
public protocol Parser<Input, Output> {
    associatedtype Input
    associatedtype Output
    func parse(_ input: inout Input) throws -> Output
}
```

dropped the clean build to **61.63 s** (`swiftbuild`, 60.58 s reported by
SwiftPM, **93 tasks**, 0 warnings, 0 external deps) and no-op builds to
**1.48 s** (`swiftbuild`) / **1.46 s** (`native`). Target split (`swiftbuild`):
`--target LilaCompiler` **55.75 s**; remaining `LilaCLI` + `LilaBench` +
`LilaCompilerTests` + links **19.59 s** (overlapped to **61.63 s** in a single
invocation).

### 2. Per-file & per-phase profile of `LilaCompiler`

Profiled with `-stats-output-dir` under `--build-system native -disable-batch-mode
--target LilaCompiler` (119 frontend jobs, **44.13 s** wall time):

- Sum of per-job wall times: **156.16 s**
- Sum of per-job CPU times: **146.68 s** (ideal 4-core floor: **36.67 s**)
- Aggregate phase CPU/wall share across all 119 jobs:
  - LLVM backend: **45.45 s** (31.0%)
  - Sema (type checking / semantic analysis): **36.65 s** (25.0%)
  - SIL (SILGen + mandatory passes + opt): **20.02 s** (13.6%)
  - Parse & import resolution: **16.47 s** (11.2%)
  - IRGen: **8.72 s** (5.9%)
  - Remaining emit-module / DWARF / driver overhead: **~19.4 s** (13.2%)

Top slowest compile jobs in `LilaCompiler`:

| Job | Wall | CPU | Parse | Sema | SIL | IRGen | LLVM | `.o` size |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `LilaCacheDTOs.swift` (8,298 LOC, 156 DTO types) | 26.77 s | 26.35 s | 0.12 s | 2.04 s | 3.21 s | 1.79 s | 14.69 s | 30.0 MB |
| `all [emit-module]` (`LilaCompiler.swiftmodule`) | 9.99 s | 9.79 s | 1.11 s | 5.10 s | 2.35 s | 0.00 s | 0.00 s | 6.9 MB* |
| `DiagnosticSourceSpan.swift` | 5.00 s | 1.98 s | 1.22 s | 0.32 s | 0.11 s | 0.05 s | 0.24 s | — |
| `DiagnosticSyntaxSpans.swift` | 4.98 s | 2.31 s | 1.11 s | 0.66 s | 0.29 s | 0.09 s | 0.46 s | 1.1 MB |
| `IRASTBridge.swift` | 4.97 s | 3.58 s | 1.35 s | 0.07 s | 0.02 s | 0.01 s | 0.06 s | — |
| `LilaCachePortableIRChunkDTO.swift` (1,110 LOC) | 3.59 s | 3.47 s | 0.10 s | 0.33 s | 0.39 s | 0.30 s | 1.74 s | 4.5 MB |
| `LilaIR.swift` (3,241 LOC) | 3.09 s | 3.07 s | 0.13 s | 0.77 s | 0.40 s | 0.14 s | 0.99 s | 2.3 MB |
| `LilaLoweredProgramCacheDTO.swift` (910 LOC) | 2.58 s | 2.54 s | 0.08 s | 0.24 s | 0.32 s | 0.18 s | 1.23 s | 3.5 MB |
| `GenericMonomorphization.swift` (2,713 LOC) | 2.28 s | 2.26 s | 0.11 s | 0.67 s | 0.39 s | 0.19 s | 0.63 s | 1.3 MB |
| `LilaBytecodeCacheDTOs.swift` (453 LOC) | 2.27 s | 2.23 s | 0.11 s | 0.18 s | 0.36 s | 0.16 s | 0.89 s | 2.5 MB |
| `ScopeResolution.swift` (2,715 LOC) | 2.20 s | 2.17 s | 0.11 s | 0.61 s | 0.37 s | 0.20 s | 0.71 s | 1.6 MB |
| `StatementChecking.swift` (2,965 LOC) | 2.16 s | 2.13 s | 0.11 s | 0.73 s | 0.30 s | 0.15 s | 0.68 s | 1.3 MB |
| `IRVerifier.swift` (2,235 LOC) | 2.00 s | 1.92 s | 0.11 s | 0.68 s | 0.30 s | 0.12 s | 0.59 s | 1.2 MB |
| `StatementAndDeclParsers.swift` (3,139 LOC) | 1.92 s | 1.91 s | 0.09 s | 0.63 s | 0.35 s | 0.11 s | 0.60 s | 1.4 MB |

\*`LilaCompiler.swiftmodule` size (`LilaCompiler.o` total is 104 MB;
`libLilaCompiler.a` is 108 MB; `LilaCompilerTests.so` is 83 MB; `lila` and
`LilaBench` are 67 MB each).

Key takeaways:

- **The 4 cache DTO files (10,771 LOC) consume 34.59 s CPU (23.6% of all
  `LilaCompiler` CPU) and emit 40.5 MB of object code.** `LilaCacheDTOs.swift`
  alone accounts for **18.0% of CPU** and **30 MB** of object code (LLVM
  backend takes **14.69 s** on that single file).
- **`all [emit-module]` takes 9.99 s wall single-threaded** and acts as a
  serial barrier before `LilaCLI`, `LilaBench`, and `LilaCompilerTests` can
  compile.
- The first 3 jobs (`DiagnosticSourceSpan.swift`, `DiagnosticSyntaxSpans.swift`,
  `IRASTBridge.swift`) pay a one-time ~1.1–1.4 s cold Clang/Swift module-cache
  population cost in Parse/Import; their actual compile CPU is 1.98–3.58 s.
- **Why `native -disable-batch-mode` (44.13 s) beat `swiftbuild` (55.75 s) for
  `--target LilaCompiler`:** in batch mode, `LilaCacheDTOs.swift` traps sibling
  files serially inside the same batch while the other cores go idle, and
  `swiftbuild` additionally performs `LilaCompiler.o` merge-object linking
  (104 MB) + `libLilaCompiler.a` archiving (108 MB).

---

## Complete Clean-Build Benchmark Matrix

| Configuration | Build system | Wall time | Notes |
|---|---|---:|---|
| Baseline (`swift-parsing`, cold fetch) | `swiftbuild` | **131.48 s** | 563 tasks, 0 warnings |
| Baseline (`swift-parsing`, post-resolve) | `swiftbuild` | **132.74 s** | resolve 0.81 s |
| Baseline (`swift-parsing`, post-resolve) | `native` | **141.37 s** | resolve 2.44 s |
| Remove `swift-parsing` | `swiftbuild` | **61.63–62.68 s** | 93 tasks (−53.1%) |
| Remove `swift-parsing` | `native` | **69.18 s** | — |
| Remove `swift-parsing` + `-Xlinker -fuse-ld=lld` | `swiftbuild` | **60.05 s** | less effective than `-Xswiftc -use-ld=lld` |
| Remove `swift-parsing` + `-Xswiftc -use-ld=lld` | `swiftbuild` | **54.97 s** | bundled LLVM `ld.lld` |
| Remove `swift-parsing` + `-Xswiftc -gline-tables-only` | `swiftbuild` | **56.14 s** | preserves file/line backtraces |
| Remove `swift-parsing` + `-use-ld=lld` + `-gline-tables-only` | `swiftbuild` | **56.95 s** | — |
| Remove `swift-parsing` + `-Xswiftc -gnone` | `swiftbuild` | **69.17 s** | default linker (`ld.gold`) |
| Remove `swift-parsing` + `-use-ld=lld` + `-gnone` | `swiftbuild` | **55.11 s** | no faster than `-gline-tables-only` |
| Remove `swift-parsing` + split `LilaCacheDTOs.swift` (8 files) | `swiftbuild` | **52.50 s** | DTO `.o` total 31.5 MB |
| Remove `swift-parsing` + split 8 DTOs + `-use-ld=lld` | `swiftbuild` | **46.71 s** | second run: 57.47 s (noisy) |
| Remove `swift-parsing` + split 8 DTOs + `-use-ld=lld` + `-gline-tables-only` | `swiftbuild` | **52.18 s** | — |
| Remove `swift-parsing` + split 8 DTOs + drop `Hashable` (~150 DTOs) | `swiftbuild` | **53.76–60.00 s** | DTO `.o` 30.3 MB (all DTOs 40.8 MB) |
| Remove `swift-parsing` + split 8 DTOs + drop `Hashable` + `-use-ld=lld` | `swiftbuild` | **49.43–52.54 s** | `libLilaCompiler.a` 107.2 MB |
| Remove `swift-parsing` + split 8 DTOs + drop `Hashable` + `-use-ld=lld` + `-gline-tables-only` | `swiftbuild` | **49.58 s** | — |
| Remove `swift-parsing` + split 8 DTOs + drop `Hashable` + `-use-ld=lld` | `native` | **52.06 s** | deprecated build system |
| Remove `swift-parsing` + split 8 DTOs + `Codable`-only DTOs (`--target LilaCompiler`, `-use-ld=lld`) | `swiftbuild` | **53.16 s** | split DTO `.o` 29.3 MB, all DTOs 38.9 MB, `LilaCompiler.o` 101.7 MB |
| Remove `swift-parsing` + split 8 DTOs + `type: .dynamic` + `-use-ld=lld` | `swiftbuild` | **47.83 s** | — |
| Remove `swift-parsing` + WMO `-Onone` (`-num-threads 4`, `-use-ld=lld`) | `native` | **106.58 s** | **regression** (serializes parse/sema/SILGen) |

Note: `-Xswiftc -whole-module-optimization -Xswiftc -Onone` fails under
`swiftbuild` (`unable to open dependencies file ... main.d`), and under `native`
it regresses clean builds to **106.58 s**.

---

## Incremental Rebuild Matrix

| Scenario | Config | `swiftbuild` (`ld.gold`) | `swiftbuild` (`ld.lld`) | `native` (`ld.lld`) |
|---|---|---:|---:|---:|
| No-op build | Baseline (`swift-parsing`) | 6.79 s | — | 1.74 s |
| No-op build | Without `swift-parsing` | 1.48 s | — | 1.46 s |
| Body-only leaf edit (`CIntrinsicEmitter.swift`) | Split 8 DTOs, no `Hashable` | 15.70 s | 14.39 s | 8.49 s |
| Top-level decl edit in leaf file (`CIntrinsicEmitter.swift`) | Split 8 DTOs (static / `.dynamic`) | 21.28 s* | 20.82 s / 19.50 s | — |
| Core IR edit (`LilaIR.swift`) | Split 8 DTOs | — | 58.60 s | — |
| Body-only test edit (`Tests/LilaParserTests.swift`) | Split 8 DTOs, no `Hashable` | 5.21 s | 4.97 s | 3.67 s |

\*Measured on unsplit `no-parsing` with default `ld.gold`.

Why a single top-level declaration edit in a leaf compiler file takes ~20 s:
it changes `LilaCompiler.swiftmodule`, which forces all **76**
`@testable import LilaCompiler` test files plus `LilaCLI` and `LilaBench` to
recompile and relink (`LilaCompilerTests.so` is 83 MB).

---

## Negative Findings (What Did Not Help)

- **Type-checker tuning:** Running `-warn-long-function-bodies=100` and
  `-warn-long-expression-type-checking=50` produced zero pathological
  expressions. The slowest items in the entire repository are **≤ 239 ms**
  (`CIntrinsicEmitter.emit`: 239 ms; synthesized
  `LilaCompileError.Kind.__derived_enum_equals`: 239 ms; several other
  `__derived_enum_equals` helpers: 107–174 ms).
- **Dropping `Hashable` / `Equatable` on the ~150 cache DTOs alone:** Object
  size for the 8 split DTO files barely moved: **31.5 MB** → **30.3 MB**
  (without `Hashable`, retaining `Hashable` on the 6 dictionary-key/constraint
  types) → **29.3 MB** (without `Hashable` or `Equatable`). Over **90%** of the
  30+ MB cost comes from `Codable` synthesis and `toCacheDTO`/`fromCacheDTO`
  mappers, not `Equatable`/`Hashable`.
- **`-whole-module-optimization -Onone`:** **106.58 s** under `native`
  (single-threads parse/sema/SILGen across 118 files) and breaks `swiftbuild`
  dependency tracking when passed via `-Xswiftc`.
- **`-gnone`:** **69.17 s** (`ld.gold`) / **55.11 s** (`ld.lld`), offering no
  gain over `-gline-tables-only` while stripping line numbers from stack traces.
- **`type: .dynamic` for `LilaCompiler`:** Only ~1.3 s faster on a leaf
  declaration edit (**19.50 s** vs **20.82 s**), because `emit-module` and
  downstream test recompilation dominate over linking.
- **`-use-ld=lld` under Swift 6.4.4 `swiftbuild` on Linux (runtime crash):**
  Passing `.unsafeFlags(["-use-ld=lld"], .when(platforms: [.linux]))` to
  `LilaCLI`, `LilaBench`, and `LilaCompilerTests` built cleanly with 0 warnings
  in **54.34 s** (**53.40 s** SwiftPM, `use-ld=lld` confirmed 16× in
  `.build/manifest.pif`), but both `lila Examples/hello.lila` and
  `LilaCompilerTests.so` immediately crashed with `SIGSEGV`
  (`Bad pointer dereference at 0x0000000000000010` in `StatementList.parse(_:)`,
  likely due to `ld.lld` + `swiftbuild`'s `-Xlinker --gc-sections` stripping or
  mislinking Swift metadata/witness relocations). Bisecting against
  `-use-ld=gold` in a scratch copy built in **57.10 s** and passed
  `BorrowingAndExclusivityTests.testNEG_bareMutWholeSlotReassignmentEscapeGuards`
  in **1.679 s**. Therefore `ld.lld` was **reverted**.

---

## Prioritized Recommendations

### P0 — Implemented & safe (~131.5 s → 60.14 s clean, −54.3%)

1. **Remove `swift-parsing` from `Package.swift` (done):** Defined the 4-line
   `public protocol Parser<Input, Output>` locally in
   `Sources/LilaCompiler/LilaParser.swift` and deleted `import Parsing` from the
   5 parser files. Eliminates all external dependencies, cuts clean builds by
   **~70 s (−53.1%)**, and cuts no-op builds from **6.79 s → 1.29 s**.
2. **Split `Sources/LilaCompiler/LilaCacheDTOs.swift` (8,298 LOC) (done):** Split
   into 8 logical domain files under `Sources/LilaCompiler/LilaCacheDTOs/`.
   Eliminates the 26.8 s single-core wall-clock floor (an even larger relative
   win on 8–16 core developer machines and CI runners).
3. ~~**Use `ld.lld` on Linux (`-use-ld=lld`)**~~ **(reverted — unsafe on Swift
   6.4.4 `swiftbuild` Linux):** Causes an immediate runtime `SIGSEGV` in
   `StatementList.parse(_:)` for both `lila` and `LilaCompilerTests.so`. Keep
   Swift's default Linux `ld.gold` linker.

### P1 — Optional / CI-specific

4. **Use `-Xswiftc -gline-tables-only` in non-interactive CI / agent loops:**
   Saves an additional ~3–6 s while preserving file/line stack traces for test
   failures and crashes.

### P2 — Longer-term architectural improvements

5. **Replace the 10,771-LOC `Codable` cache DTO mirror layer:** Encode/decode
   domain types directly with `LilaCompactBinaryCoder` (avoiding the 156+
   `Codable` DTO structs and `toCacheDTO`/`fromCacheDTO` mappers). This
   reclaims up to **~24% of `LilaCompiler` compile CPU** and **~40.5 MB** of
   debug object code, and addresses the disk-cache serialization bottleneck
   previously noted in `Reports/test_suite_build_time_2026-12-25.md`.
6. **Split `LilaCompiler` into layered SwiftPM targets** using Swift 6
   `package` visibility (e.g., `LilaCore`/`LilaAST`, `LilaParser`,
   `LilaFrontend`, `LilaIR`, `LilaBackends`, `LilaCache`). This shrinks the
   single-threaded **9.99 s** `emit-module` gate and stops edits to a leaf
   backend file from forcing all 76 test files to recompile.

---

## Implementation & Post-Change Measurements

### Changes applied

1. **Removed `swift-parsing` dependency:**
   - Updated `Package.swift` (removed `swift-parsing` package and `Parsing` target dependency; zero external dependencies remain).
   - Deleted `Package.resolved`.
   - Defined `public protocol Parser<Input, Output>` locally in `Sources/LilaCompiler/LilaParser.swift`.
   - Removed `import Parsing` from:
     - `Sources/LilaCompiler/LilaParser/TypespecAndGenericParsers.swift`
     - `Sources/LilaCompiler/LilaParser/StatementAndDeclParsers.swift`
     - `Sources/LilaCompiler/LilaParser/ExpressionParsers.swift`
     - `Sources/LilaCompiler/LilaParser/LexiconAndPrimitives.swift`
2. **Split `Sources/LilaCompiler/LilaCacheDTOs.swift` (8,298 LOC → 8 domain files):**
   - Deleted `Sources/LilaCompiler/LilaCacheDTOs.swift`.
   - Created `Sources/LilaCompiler/LilaCacheDTOs/` containing all 463 top-level declarations (157 DTO records + 306 codec extensions; verified 7,808 identical non-comment code lines):
     - `CoreAndIRPrimitivesDTOs.swift` (1,000 lines; 21 records, 34 codecs)
     - `ASTDeclAndPatternDTOs.swift` (878 lines; 27 records, 54 codecs)
     - `ASTExprStmtAndTypeDTOs.swift` (1,436 lines; 19 records, 38 codecs)
     - `IRLayoutAndTypeDTOs.swift` (1,418 lines; 27 records, 54 codecs)
     - `IRIntrinsicDTOs.swift` (1,018 lines; 4 records, 8 codecs)
     - `IRFunctionAndModuleDTOs.swift` (746 lines; 14 records, 28 codecs)
     - `ModuleTreeAndTokenDTOs.swift` (674 lines; 15 records, 30 codecs; includes standalone `extension LilaModuleTree`)
     - `TypeCheckerAndCheckDeltaDTOs.swift` (1,192 lines; 30 records, 60 codecs)
3. **Attempted and reverted `ld.lld` linker setting:**
   - Added `.unsafeFlags(["-use-ld=lld"], .when(platforms: [.linux]))` to `LilaCLI`, `LilaBench`, and `LilaCompilerTests`.
   - Cold clean build completed in **54.34 s** (**53.40 s** SwiftPM, 0 warnings), no-op in **1.31 s** (**0.61 s** SwiftPM).
   - Both `lila Examples/hello.lila` and `swift test --skip-build` immediately crashed with `SIGSEGV` (`Bad pointer dereference at 0x0000000000000010` in `StatementList.parse(_:)`).
   - Bisected against `-use-ld=gold`, which built in **57.10 s** and passed `BorrowingAndExclusivityTests.testNEG_bareMutWholeSlotReassignmentEscapeGuards` in **1.679 s**.
   - Reverted `linuxLLDLinkerSettings` from `Package.swift` so Swift's default Linux `ld.gold` linker is used.

### Before vs. After (cold clean build, 4 vCPUs, Ubuntu 24.04, Swift 6.4.4)

| Metric | Baseline (`swift-parsing` + monolithic DTOs) | With `ld.lld` (reverted — SIGSEGV) | Final (no `swift-parsing` + 8 DTO files, default `ld.gold`) | Change vs. Baseline |
|---|---:|---:|---:|---:|
| Cold clean `swift build --build-tests` (wall) | **131.48 s** | 54.34 s | **60.14 s** | **−71.34 s (−54.3%)** |
| SwiftPM reported build time | 117.05 s | 53.40 s | 59.11 s | −57.94 s (−49.5%) |
| No-op `swift build --build-tests` (wall) | **6.79 s** | 1.31 s | **1.29 s** | **−5.50 s (−81.0%)** |
| No-op SwiftPM reported build time | 2.47 s | 0.61 s | 0.61 s | −1.86 s (−75.3%) |
| Build tasks | 563 | 93 | **93** | **−470 (−83.5%)** |
| External package dependencies | 4 pinned (5 fetched) | 0 | **0** | **−100%** |
| Compiler/linker warnings | 0 | 0 | **0** | — |
| `lila Examples/hello.lila` smoke test | pass | **SIGSEGV** | **pass** (`Hello LILA world!`) | — |
| Full debug `swift test --skip-build` | 1,012 passed (462.165 s XCTest / 464.17 s wall) | **SIGSEGV** | **1,012 passed, 0 failures** (469.86 s XCTest / 470.63 s wall) | — |

### Verification

- `swift build --build-tests` (after `rm -rf .build`): exit code `0`, **0 warnings**, **60.14 s** wall (**59.11 s** SwiftPM, 93 tasks).
- No-op `swift build --build-tests`: exit code `0`, **1.29 s** wall (**0.61 s** SwiftPM).
- `.build/out/Products/Debug-linux-x86_64/lila Examples/hello.lila`: exit code `0`, printed `Hello LILA world!`.
- Full debug `swift test --skip-build`: **1,012 tests, 0 failures** in **469.86 s** XCTest (**470.63 s** wall).
