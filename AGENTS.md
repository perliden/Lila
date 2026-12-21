## 1. Project Pointers
- Consult `docs/LANGUAGE_REFERENCE.md` and `docs/language/` before changing language syntax, semantics, stdlib APIs, or user-facing diagnostics.
- Living deep-dive language specifications live in `docs/language/`—read only the doc(s) relevant to your task. If a doc conflicts with `docs/LANGUAGE_REFERENCE.md` or existing code, flag the discrepancy rather than silently picking one.
- `Prompts/` stores implementation prompts (together with any follow-up clarifications) as a historical archive; do not treat `Prompts/` as authoritative over `docs/LANGUAGE_REFERENCE.md`, `docs/language/`, or compiler source.
- `Reports/` holds post-implementation and audit summaries referencing the original prompt(s).
- Ongoing technical debt and deferred cleanups live in `docs/CODE_HEALTH.md` (read it when logging findings or running a cleanup pass, not upfront on every task).

## 2. Verification Gates & Documentation Workflow (Required Before Finishing)
- `swift build --build-tests` must succeed with **0 warnings** across all library, executable, and test targets.
- The **full** `swift test` suite must pass in **debug (`-Onone`) mode** (targeted `--filter` runs are fine while iterating, but run the complete suite before finishing).
- Negative compiler/runtime tests must assert the **specific expected error case** (and `SourceSpan`, where applicable), not merely that an error was thrown.
- **Prompt archive (`Prompts/`):** Save new implementation prompts—along with any clarifications resolved during implementation—in `Prompts/`.
- **Living language documentation (`docs/LANGUAGE_REFERENCE.md` & `docs/language/`):** Whenever user-facing syntax, semantics, diagnostics, or stdlib APIs change:
  - Update `docs/LANGUAGE_REFERENCE.md` and include a good amount of clear, realistic LILA code examples.
  - Fold all detailed formal rules, edge cases, and a good amount of examples into the corresponding existing file(s) under `docs/language/`, or create a new focused file in `docs/language/` if applicable and cross-link it from `docs/LANGUAGE_REFERENCE.md`.
- **Implementation report (`Reports/`):** After each implemented prompt, write a summary file in `Reports/` (e.g., `Reports/<topic>_YYYY-MM-DD.md`) that references the original prompt in `Prompts/` and summarizes all changes made and any findings discovered.

## 3. Swift Code-Quality Standards

### Structure & Readability
- **Small, cohesive functions:** Break up long functions and large `switch` dispatchers by extracting multi-step branches into `private` helpers; keep trivial branches and hot VM inner-loop cases inline.
- **Deduplicate locally:** Extract repeated guard/unwrap chains, read-modify-write sequences, and mode/error checks into small helpers instead of copy-pasting across cases.
- **Minimal visibility:** Default new types, properties, and helpers to `private` or `internal`; use `public` only when required across module boundaries.
- **Clean data modeling:** Prefer small named `struct`s over multi-element tuples or tuple arrays (for clarity and synthesized `Equatable`), and small `private enum`s over magic numbers or string tags.

### Linux `-Onone` Stack-Frame Hygiene
- Swift's debug compiler allocates stack slots for all locals across every branch up front, and Linux Swift Concurrency worker threads have an 8 MB stack limit.
- Keep recursive checker, lowerer, and VM frames small: extract large `switch` branches into non-inlined `private` helpers so sibling branches do not share one parent stack frame, and avoid returning large composite tuples from recursive functions.

### Defensive Swift & Correctness
- **Exhaustive switches on compiler enums:** Never use `default:` in semantic dispatch or transformation switches over compiler enums (`LilaStmt`, `LilaExpr`, `LilaType`, `IRInstruction`, `BytecodeOp`, effect/mode enums) so new cases fail to compile until handled. For narrow 1–2 case queries, prefer `if case` / `guard case`.
- **No silent error swallowing:** Do not use `default:` fallbacks, `compactMap`, `try?`, silent `??` defaults, or silent early returns to drop or coerce malformed internal state—validate and throw an explicit error.
- **No process crashes in throwing paths:** Inside `throws` functions, prefer throwing an appropriate `LilaCompileError` or `LilaRuntimeError` (e.g., `invalidControlFlow`) over `fatalError(...)`, force-unwraps (`!`), or unchecked indexing on dynamic indices so REPL and test runs fail cleanly.
- **Overflow-safe bounds checks:** Write `len < count` rather than `len + 1 <= count`, and check `len <= count && offset <= count - len` rather than `offset + len <= count`, on `Int`/`Int64`.
- **Lifecycle invariants:** Whenever a type tracks liveness or ownership state (`isCleanedUp`, `isAlive`, `isMoved`, terminal state enums), enforce it consistently across all read, write, transition, and cleanup paths (ideally through a shared guard helper).
- **Deterministic output:** Never rely on `Dictionary` or `Set` iteration order when emitting IR, bytecode, diagnostics, or deterministic snapshots; sort explicitly or use ordered storage.

### Concurrency & Comments
- **Prefer real `Sendable` first; mandatory comment on `@unchecked Sendable`:** Prefer genuinely `Sendable` designs (value types, actors, lock-encapsulated wrappers). Every `@unchecked Sendable` type must have a brief comment directly above it explaining *why* it is safe (e.g., lock-protected, task-confined, uniquely owned, or immutable after init).
- **Escaping closures & `Task.detached`:** Explicitly hoist only needed values into locals/capture lists before launching detached tasks or escaping closures—never implicitly capture `self` (e.g., a parent VM or mutable context).
- **Comment non-obvious invariants only:** Concisely document subtle ordering or safety rules (drop/deinit order, stack-depth snapshots, intentional asymmetries) and update them if changed; avoid comments that restate obvious code.

## 4. Workflow & Code Health Watchlist

### Stay Focused During Feature Work
- **Separate features from refactors:** Do not refactor broadly while implementing a feature or bug fix.
- **Fix immediately** *only* if an issue is trivial and strictly local (roughly ≤15 lines inside a function/type you are already editing, no cross-file/API changes, no scope expansion). Briefly note any such fix in your final summary.

### What to Watch For in Code You Touch
1. **Shotgun surgery:** One language/compiler rule requiring coordinated edits in multiple places.
2. **Hairy or opaque logic:** Tangled control flow, implicit state coupling, or undocumented invariants.
3. **Brittle patterns:** Catch-all `default:` switches on compiler enums, duplicated predicates/traversals, stringly-typed conventions, questionable `@unchecked Sendable` types, or unnecessary `public` APIs.
4. **Latent bugs & edge-case holes:** Unchecked lifecycle invariants, missing resets, overflow-prone bounds checks, or `-Onone` stack-frame hazards.

### Logging Findings to `docs/CODE_HEALTH.md`
- **Log all medium/large findings directly in `docs/CODE_HEALTH.md`** (and briefly list what you logged—calling out any `[Bug]` items prominently—at the end of your final response).
- **Deduplicate first:** Skim `docs/CODE_HEALTH.md` before adding new entries. If an issue is already tracked, append a brief dated note to the existing entry if it caused friction again.
- **Format:** Do not use global sequential numbering. Group new entries as bullets under a dated context header (e.g., `### YYYY-MM-DD — <feature/context>`, with a spec/report link if applicable). Each bullet should include:
  - Severity tag (`[Bug]` or `[Debt]`)
  - File and symbol reference(s)
  - Why it hurts correctness or maintainability
  - A 1–2 sentence fix sketch
- **No noise:** Skip generic style nitpicks. If you found no concrete medium/large issues in code you touched, leave `docs/CODE_HEALTH.md` untouched and omit the findings summary.
- **Clean up when fixed:** Remove resolved entries from `docs/CODE_HEALTH.md` when completing a cleanup pass.

## 5. Scratch Files (OpenCode Agents Only)

- **Scope:** Only OpenCode agents should use `.opencode/tmp/`. Antigravity agents also operate on this project and use their own directory; OpenCode agents must not use or modify the Antigravity directory.
- **OpenCode scratch directory:** Write temporary files, logs, and intermediate outputs under `.opencode/tmp/` in the project root. Create the directory if needed.
- **Forbidden locations:** Do not write OpenCode scratch files to `/tmp` or anywhere outside the project.
