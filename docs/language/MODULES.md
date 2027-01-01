# Modules & Visibility

This document specifies LILA's module system: file-level and inline `module` declarations, multi-file merging, `open` / `public open` directives, hierarchical visibility, effective visibility, `std.prelude`, and module-level constants. For a concise overview, see [LANGUAGE_REFERENCE.md](../LANGUAGE_REFERENCE.md#1-program-structure-modules--entry-point).

---

## 1. Core Design Principles

- **Explicit logical names:** Modules are declared with `module Foo.Bar`; filenames never silently determine module identity.
- **No `import` keyword:** LILA discovers `.lila` files from the compiler inputs and standard library (`LilaStandardLibrary/`), builds the logical module tree, and uses `open` solely to bring exported symbols into unqualified scope.
- **Directory hierarchy & merging:** Multiple files declaring the same module path merge into one logical module. Parent modules exist implicitly whenever a child module exists (e.g., `std.channels` exists if `std.channels.oneshot` exists).
- **Hierarchical privacy:** `public`, `private`, and `fileprivate` enforce clean encapsulation boundaries without header files.
- **Effective visibility:** A `public` declaration may never expose a less-visible type in its public signature.

---

## 2. Syntax & Grammar

### Module Declarations

1. **File-level module header** (braceless, at the top of a `.lila` file after optional `@strictness(...)` and doc comments):
   ```lila
   module my.app.parser
   ```
   A file without a `module` header is compiled as the **entry file** (root entry module).

2. **Inline nested module** (braced, inside a file or another inline module):
   ```lila
   public module Geometry {
       public struct Point {
           x: Int
           y: Int
       }
   }
   ```
   Visibility modifiers on inline modules may be `public`, `private`, or `fileprivate`. An inline `@strictness(...)` annotation precedes visibility (and follows doc comments):
   ```lila
   /// Strict internal helpers.
   @strictness(laborious)
   private module Helpers {
       public fn double(x: Int) -> Int = x * 2
   }
   ```

### `open` and `public open` Directives

`open` brings symbols from another module into unqualified lexical scope. It never loads files; the target module must already exist in the program or standard library.

```lila
open std.channels                                  // Whole-module open
open std.collections as cols                       // Module alias
open std.string { StringSlice, asSlice }           // Selective open
open std.math { sqrt as root, PI }                 // Selective open with item alias
public open std.collections { Array, FixedArray }  // Re-export (used in std.prelude)
```

- Opening `{ ... }` must appear on the **same line** as `open <path>`.
- `public open` re-exports the opened symbols to consumers of the current module (for example, `std.prelude` and `std.channels` re-export submodule symbols this way).
- `open` (without `public`) is also allowed inside `where` blocks (see [WHERE_MODULES.md](WHERE_MODULES.md)).
- Under `@strictness(moderate)` and `@strictness(laborious)`, unused `open` directives produce `[unusedOpen]` warnings/errors.
- Modules are compile-time namespaces only—they are not first-class values or types.

---

## 3. Multi-File Merging & Entry Point

- Multiple `.lila` files with the same `module A.B` header merge into a single logical module. Forward and cross-file references work across merged files without ordering constraints.
- Duplicate declaration names within the same merged module are compile-time errors.
- Directories passed to `lila run` / `lila check` are scanned recursively for `.lila` files in deterministic sorted order.
- Standalone execution requires `fn main()` (taking no parameters, non-generic, returning `Void`, `Int32`, or `Int`) in the entry file.
- Standard library files under `LilaStandardLibrary/std/` are loaded automatically and pruned of declarations unreachable from user code.

---

## 4. Implicit Prelude (`std.prelude`)

Every module and entry file implicitly has `std.prelude` open at lower precedence than explicit local declarations and explicit `open` directives. In addition to compiler built-ins (`Int*`, `UInt*`, `Float*`, `String`, `Bool`, `Void`, `Optional<T>`, `Result<T, E>`, `Debug.println`, `reflect.*`), `std.prelude` publicly re-exports:

- `std.collections`: `Array`, `FixedArray`, `Slice`, `MutSlice`, `Contiguous`, `MutContiguous`, `Iterator`, `SliceIter`, `MutSliceIter`, `emptySlice`, `tryAt`, `tryAtMut`, `iter`, `iterMut`, `MoveSlice`, `takeMove`, `splitAt`, `splitBalanced`, `consumeEachView`
- `std.string`: `StringSlice`, `emptyStringSlice`
- `std.ranges`: `Range`, `ClosedRange`
- `std.assert`: `assert`, `assertEq`, `panic`
- `std.io`: `print`, `println`

All other standard library modules (such as `std.channels`, `std.fs`, `std.time`, `std.env`, `std.random`, `std.math`, `std.cmp`, `std.convert`, `std.path`, `std.optional`, `std.result`, `std.threads`, and `std.collections` extras like `Deque`, `Map`, `Set`, and algorithms) are accessed via qualified path or explicit `open`.

---

## 5. Visibility, Hierarchical Privacy & Effective Visibility

| Modifier | Visibility Scope |
| :--- | :--- |
| `public` | Visible to the declaring module, its descendants, and external callers (capped by enclosing module visibility) |
| `private` *(default on top-level/module decls)* | Visible to the declaring module and its descendant submodules; hidden from parent/sibling/external modules |
| `fileprivate` | Visible only within the same source file / module subtree restricted to that file |

### Effective Visibility & Non-Leakage

A declaration's **effective visibility** is the intersection of its own visibility and the visibility of every enclosing module. Every type referenced in a `public` or `private` declaration's signature (parameter types, return types, struct fields, `public` object fields/methods/`init`/operators, union variant payloads, `newtype` underlying types, typespec constraints/bodies, `alias` targets, and `comptime` param types) must have effective visibility at least as wide as the declaration itself; otherwise compilation fails with a public-signature leakage error.

> [!NOTE]
> Module visibility (`public`, `private`, `fileprivate`) is distinct from `object` member visibility (`public`, `private`, `isolated`). See [ISOLATED_OBJECTS.md](ISOLATED_OBJECTS.md).

---

## 6. Module Constants, Shadowing & Lexical Lookup

- Module-level `let` and `var` declarations are initialized in declaration order before `fn main()` runs.
- Accessing a mutable `var` global or non-`Frozen` `let` global requires `Globals.Read` / `Globals.Write` effects (see [SIDE_EFFECTS.md](SIDE_EFFECTS.md)); reading a `Frozen` top-level `let` global is effect-free.
- Lookup precedence from innermost to outermost:
  1. Local block/parameter bindings and enclosing `where` module declarations
  2. Current module declarations (and `public` declarations of its merged files)
  3. Explicit `open` directives in scope
  4. Implicit `std.prelude` and compiler built-ins
- Local bindings cannot shadow built-in type/typespec names or visible module names.
- Ambiguous unqualified lookup across multiple `open` directives is a compile-time error; qualify with the module path or use selective `open ... as ...`.

---

## 7. Standard Library Module Tree

Implemented modules under `LilaStandardLibrary/std/`:

`std.prelude`, `std.assert`, `std.channels` (`std.channels.oneshot`, `std.channels.channel`, `std.channels.mpsc`, `std.channels.mpmc`), `std.cmp`, `std.collections`, `std.convert`, `std.env`, `std.fs`, `std.io`, `std.math`, `std.optional`, `std.path`, `std.random`, `std.ranges`, `std.result`, `std.string`, `std.threads`, `std.time`.

See [STANDARD_LIBRARY.md](STANDARD_LIBRARY.md) for API summaries.

---

## 8. Interaction with `where`, `comptime` & REPL

- `where` modules are private declaration-local compile-time modules attached to functions, objects, object members, or union methods/operators; they may contain non-`public` `open` directives but not nested `module` declarations. See [WHERE_MODULES.md](WHERE_MODULES.md).
- `comptime { ... }` blocks and `comptime fn` declarations respect module visibility identically to runtime code.
- In interactive REPL mode (`lila`), top-level file `module` headers and top-level `@strictness(...)` directives are rejected; inline `module Name { ... }` blocks and `open` directives are supported.
