# Prompts Archive (Historical)

The files in this directory are **read-only historical implementation prompts and design drafts** preserved for reference.

Earlier prompts may have been superseded by later ones or by subsequent compiler changes—for example:

- `State` / `State.Read` / `State.Write` → `Globals` / `Globals.Read` / `Globals.Write`
- Standalone purity / empty-effect annotations → `@sideEffects(Pure)` / `@sideEffects(Contained)`
- Internal isolated pointer syntax → `link T` (`multiple mut ptr T`)
- `SlicePair<T>` / `MutSlicePair<T>` wrapper structs → native tuples `(local Slice<T>, local Slice<T>)` / `(local MutSlice<T>, local MutSlice<T>)`
- Legacy thread module name → `std.threads`
- Legacy scoped pointer modifiers → `view T` / `mut T`
- Old `NoDeinit` rules → unified `Escapable` / `Copyable` / `NoDeinit` / `Frozen` lattice

Current, living language documentation lives in:

- [../docs/LANGUAGE_REFERENCE.md](../docs/LANGUAGE_REFERENCE.md) — main language reference
- [../docs/language/](../docs/language/) — consolidated deep-dive reference documents aligned with the current compiler and standard library
