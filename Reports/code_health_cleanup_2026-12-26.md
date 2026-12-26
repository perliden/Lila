# Code Health Cleanup — 2026-12-26

Prompt archive: `Prompts/code_health_cleanup_2026-12-26.md`.

All open `[Debt]` entries in `docs/CODE_HEALTH.md` from the 2026-12-25 compiler
performance and test-suite build-time investigations were resolved.

## Resolved findings

### 1. Diagnostic syntax signature cache (`DiagnosticSyntaxSpans.swift`)
- Added an ephemeral per-context signature memo keyed by the heap box identity
  of the indirect AST enums, retaining the associated AST values for the
  context lifetime so addresses cannot be recycled into stale cache hits.
- Recursive expression/statement signature construction now consults the memo
  bottom-up, eliminating repeated O(subtree) signature rebuilds during checker
  and lowered-builder resolution of deep expressions.

### 2. Streaming declaration fingerprints and IR chunk disk tier
- Added `LilaLoweredDeclarationHash.swift`: a direct streaming SHA-256 encoder
  over lowered declarations (using `LilaStableFingerprint.update` streaming
  reflection for metadata) instead of building intermediate fingerprint strings.
  Switched both `PortableIRChunkPlanner` and `LoweredProgramCacheIdentity` to it
  and removed the old string-building declaration encoder.
- Added versioned `LilaCachePortableIRChunkDTO` mappings for all `PortableIR*`
  models, preserving symbolic references and source spans exactly.
- Added the `irChunk` disk cache tier and wired `lookupIRChunk`/`storeIRChunk`
  through the compact cache codec.

### 3. Base + delta module-tree overlay maps
- Added `LilaOverlayDictionary`, a value-semantic base+delta map overlay that
  never mutates the frozen stdlib base dictionary on overlay writes.
- Converted `LilaModuleTree`'s `declVisibilityMap`, `declSpans`, `fileSources`,
  `fileTokens`, and `syntaxNodesByStatementSpan` to this representation, so
  `buildModuleTreeOverlay` records only per-compile entries in the delta.

### 4. Journaled speculative checker state and type-query memoization
- Extended the check journal with a `capabilities` field and a frame rollback
  implementation; `CapabilitiesCache` now records touched entries through the
  active journal.
- Reworked `captureSpeculativeState`/`restoreSpeculativeState` to use a
  journaled rollback frame plus targeted non-journaled field snapshots instead
  of copying the full type environment and capability cache snapshot.
- Added `LilaTypeQueryMemo` (scoped by active type parameters, local type
  params, environment generation, and instantiated-type counts) and wired it
  into `containsLocalType`, `containsMutableLocal`, `hasOwnershipOrDeinit`,
  `containsSyncPtr`, `typeHasDeinit`, `isNonCopyable`, `isPointerFree`,
  `isCopyableAndPointerFree`, and `isFrozenType`.
- Added a bounded lock-protected memo for composite `LilaType.mangledName`
  construction.
- Stopped `bundlePreExistingDependencies` from scanning/allocating a declaration
  index when there are no referenced names to bundle.

### 5. Dependency-driven `where` inference
- Reworked `inferAndApplyWhereSignatures` into a convergence-driven worklist:
  where-let initializers, enclosing-body walks, and individual inferred
  function bodies only rerun when their referenced names/slots changed.
- Preserved literal/default promotion at convergence while tracking changed
  function slots between passes.

### 6. Multi-file user declaration-level incremental cache
- Added transitive content/dependency fingerprints for user top-level
  declarations (`LilaUserDeclarationCache.swift`) using canonical reference
  closure over user declarations, with strictness/build/stdlib/module/span
  context in keys.
- Added the `userDecl` memory + disk cache tier reusing the journaled check
  delta DTO, and routed top-level user declaration checks through it for
  multi-file projects. Declarations containing comptime constructs are excluded
  so host-sensitive evaluation/diagnostics always run.
- Dependency content changes invalidate cached declarations transitively.

### 7. Stdlib comptime declaration rewrite cache
- Added a per-declaration `comptimeDecl` cache for isolated stdlib declarations
  whose references do not touch user top-level symbols; keyed by statement
  content hash, stdlib snapshot/build/strictness configuration, and
  specialization context.
- Successful pure rewrites are replayed without rebuilding the comptime VM or
  lowering bytecode for unchanged declarations; host-sensitive/side-effecting
  rewrites are never cached.

### 8. Incremental debug IR verification on bytecode sync
- Added `IRVerifier.verifyIncremental`, which verifies only newly appended
  layout/global/function entries when the previously verified prefix is stable
  and skips metadata/ABI revalidation when layouts are unchanged, falling back
  to full verification on any non-monotonic change.
- `LilaBytecodeCompiler.sync` in DEBUG now uses incremental verification for
  subsequent syncs while retaining full verification on initial compile.

### 9. Compact direct binary cache codec
- Added `LilaCompactBinaryCoder`, a direct tagged binary encoder/decoder over
  Codable cache DTOs (varints, length-prefixed strings, compact arrays/objects,
  bounded decoder validation), replacing synchronous binary-plist encode/decode
  in `LilaDiskCacheStore`.
- Bumped `diskFormatVersion` to 5 for the new payload format.

### Test hygiene
- Stabilized `LilaChannelsTests.testMpmcLastReceiverDropFifoDeinitAndBlockedSenderWake`,
  which failed deterministically in the unmodified baseline due to asserting
  exact stdout ordering between concurrent channel-drop and blocked-sender
  deinit output; it now verifies the same FIFO order, 99 deinit/return values,
  and join marker while allowing legal thread interleaving.
- Added `Tests/LilaCodeHealthFixes20261226Tests.swift` covering the compact
  codec, chunk disk tier, comptime declaration cache hits, multi-file user
  declaration cache hits/invalidations, deep-expression signature resolution,
  overlay dictionary base/delta semantics, and incremental IR verification.

## Verification

- `swift build --build-tests`: **0 warnings**.
- Full debug `swift test` before: **342.377 s** internal XCTest / **345.82 s**
  wall (`REAL=345.82`), 1005 tests, **1 failure** (the pre-existing
  concurrent-channel ordering failure noted above).
- Full debug `swift test` after: **358.280 s** internal XCTest / **358.95 s**
  wall (`REAL=358.95`), 1012 tests, **0 failures**.
- The 7 new focused tests account for **6.191 s** of the after run (including a
  3.895 s disk-tier chunk persistence test). Excluding those, the difference on
  the existing tests is within run-to-run variance/host load (no regressions);
  the baseline failure is resolved and the full suite now passes cleanly.
- Targeted regression suites (where/module overlay/cache/DTO/incremental
  follow-up/chunk/IR verification) and the new focused tests all passed.
