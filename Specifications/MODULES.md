# Module System (`module`, `open`)

**Updated: 30 November 2026 — Normative Language Specification**

LILA modules are **compile-time namespaces** used to organize declarations and control access to them. A module has no runtime identity, storage, instantiation, allocation, or initialization, and exists independently of physical source files. The central principle of the module system is:

**Modules organize names; files organize implementation.**

---

## 1. Overview & Design Principles

LILA combines F#-like module ergonomics with Rust-like hierarchical privacy while allowing multiple physical `.lila` source files to contribute to a single logical module.

A LILA module:
- Has **zero runtime representation** (no runtime module objects, dispatch tables, or module initialization order).
- Organizes functions, compile-time constants (`let`), `struct`s, `union`s, `object`s, `synchronized object`s, `newtype`s, `alias`es, `typespec`s, `comptime` blocks, `open` / `public open` directives, and nested submodules.
- Is identified solely by its **logical module path**, never by physical filenames.

### Core Design Principles

1. **One logical module can span multiple files.** Any number of `.lila` files may declare the same `module` path and merge into a single namespace.
2. **Files in the same directory contribute to the same module by convention.** Directory layout mirrors the logical module tree, with warnings emitted when a file's directory diverges from its declared module path (for both user code and `LilaStandardLibrary/`).
3. **Subdirectories correspond to nested modules**, addressed with dotted module syntax (`math.statistics`).
4. **Parent modules can exist implicitly** without requiring their own `.lila` source file.
5. **File names do not determine qualified names.** Moving a declaration between files in the same module does not change how callers name or import it.
6. **Module names, directory names, and filenames use `lowercase_snake_case`**; types and objects use `PascalCase`; functions and variables use `camelCase`.
7. **Modules are compile-time namespaces**, never values or types.
8. **Privacy follows the logical module hierarchy**, augmented by `fileprivate` for intra-file helpers that must remain private to a single `.lila` source file.
9. **`open` is lexically scoped and file-local** in multi-file modules, supports selective imports, module aliases, and explicit `public open` re-exports.
10. **Standard library modules live under a single reserved `std` root**, with a lower-precedence `std.prelude` automatically opened so core types and helpers work out of the box without polluting user namespaces.
11. **Local bindings may shadow module names** in expression position while preserving module resolution in type position.
12. **The compiler builds a logical module tree independent of individual source files**, separating logical module identity from physical file layout and pruning unreachable stdlib declarations before checking and lowering.

---

## 2. Examples

### Multi-File Flat Module

Multiple `.lila` files in the `collection/` directory contribute to the single logical module `collection`:

```text
collection/
    list.lila
    dictionary.lila
    set.lila
    algorithms.lila
```

```lila
// collection/list.lila
module collection

// Private to the logical `collection` module, accessible from dictionary.lila
func nextCapacity(current: Int) -> Int {
    if current == 0 { return 4 }
    return current * 2
}

public struct List<T> {
    items: Array<T>
}
```

```lila
// collection/dictionary.lila
module collection

public struct Dictionary<K, V> {
    capacity: Int
}

public func defaultDictionaryCapacity() -> Int {
    // Cross-file access to private declaration in the same logical module
    return nextCapacity(0)
}
```

Because filenames never enter qualified names, `List` is addressed as `collection.List`—**not** `collection.list.List`. Reorganizing declarations across files in `collection/` preserves all external qualified names.

### Directory Hierarchy & Implicit Parent Modules

Subdirectories correspond to nested modules via dotted syntax:

```text
math/
    constants.lila
    statistics/
        mean.lila
        variance.lila
        helpers.lila
    geometry/
        vector.lila
        matrix.lila
```

```lila
// math/constants.lila
module math

public let piApprox := 3.14159

// math/statistics/mean.lila
module math.statistics

public func calculateMean(values: Array<Float>) -> Float { ... }

// math/statistics/variance.lila
module math.statistics

public func calculateVariance(values: Array<Float>) -> Float { ... }

// math/statistics/helpers.lila
module math.statistics

func sumFloats(values: Array<Float>) -> Float { ... }

// math/geometry/vector.lila
module math.geometry

public struct Vector2 {
    x: Float
    y: Float
}
```

The compiler combines these files into a single logical module hierarchy:

```text
math
├── (constants.lila)
├── statistics
│   ├── (mean.lila)
│   ├── (variance.lila)
│   └── (helpers.lila)
└── geometry
    ├── (vector.lila)
    └── (matrix.lila)
```

Parent modules do **not** require their own `.lila` file. If `math/statistics/mean.lila` declares `module math.statistics` and no file declares `module math`, the compiler automatically creates `math` as an implicit `public` parent module.

### File-Level vs. Inline Nested Modules & Hierarchical Privacy

A module file may define inline braced submodules for finer-grained logical encapsulation:

```lila
// math/statistics/mean.lila
module math.statistics

// Private to `math.statistics` and its descendants (including inline and file-backed submodules)
func clampCount(n: Int) -> Int {
    if n < 1 { return 1 }
    return n
}

// Private nested module (visibility omitted -> defaults to `private`)
module helpers {
    public func safeDivide(total: Float, count: Int) -> Float {
        // Descendant can access ancestor's private declaration `clampCount`
        return total / Float(clampCount(count))
    }
}

// Public nested module accessible to external callers
public module distributions {
    open helpers

    public struct NormalDistribution {
        mean: Float
        stdDev: Float
    }

    public func unitAverage(total: Float, count: Int) -> Float {
        return safeDivide(total, count)
    }
}
```

External code may call `math.statistics.distributions.unitAverage(10.0, 2)` and construct `math.statistics.distributions.NormalDistribution`, but cannot access `math.statistics.clampCount` or `math.statistics.helpers.safeDivide`.

### Qualified Access & `open`

```lila
// main.lila (entry file)
open math.statistics

func printUnitMean() {
    open math.statistics.distributions
    let dist := NormalDistribution(mean: 0.0, stdDev: 1.0)
    println(dist)
}

func main() {
    // Qualified access without `open`
    let numbers := collection.List(items: [1, 2, 3, 7])
    println(numbers)

    // Unqualified access via file-level `open math.statistics`
    println(calculateMean([1.0, 2.0, 3.0, 7.0]))
    printUnitMean()
}
```

---

## 3. Syntax & Formal Grammar

`module`, `open`, `public`, `private`, and `fileprivate` are lowercase reserved keywords in LILA. (`as` is parsed contextually inside `open` directives and is not a globally reserved keyword.)

### Declaration Forms

There are two module declaration forms:

1. **File-Level (Braceless) Module Declaration**: `[public | private] module <seg1>[.<seg2>...]`
   - Must be the first declaration in the file (only leading whitespace and comments may precede it).
   - Applies to the entire remainder of the file and does **not** use braces.
   - At most one file-level module declaration is permitted per file.
   - Omitting visibility defaults to `public`; explicit `public` is equivalent.
   - `private` is permitted **only** on dotted paths with **two or more segments** (`private module parent.child` or `private module a.b.c`): intermediate ancestors are created/merged as `public` (unless already `private`), while the final segment is `private` to its parent module and descendants. Single-segment `private module foo` is a compile-time error (`privateFileLevelModule`).
   - `fileprivate` is forbidden on file-level module headers (`fileprivateNotAllowed`).
   - Forbidden inside inline `module { ... }` blocks, inside functions, inside `where` modules, and in the interactive REPL.
   - Top-level segment `std` (and any `module std.*` path) is reserved for `LilaStandardLibrary/` (`reservedModuleName` in user code).

2. **Inline Nested (Braced) Module Declaration**: `[public | private | fileprivate] module <seg1>[.<seg2>...] { ... }`
   - Uses braces; the opening `{` **must** appear on the same line as `module <path>`. Placing `{` on a subsequent line is a parse error.
   - Defaults to `private` when visibility is omitted.
   - For dotted nested paths (`module a.b { ... }`, `public module a.b { ... }`, `fileprivate module a.b { ... }`), the declared visibility applies to **every** segment created by that declaration.
   - May appear alongside other module-level declarations (in a file-level module, entry file, or another inline module) and may nest arbitrarily.
   - Forbidden inside function/method bodies (`moduleInsideFunction`) and inside `where` modules (`whereDeclNotAllowed`).

### `open` and `public open` Directives

`open` supports four forms:
- **Whole-module open**: `open <seg1>[.<seg2>...]` — brings all visible declarations, re-exports, and visible child modules of the target module into scope.
- **Module alias**: `open <seg1>[.<seg2>...] as <alias>` — binds `<alias>` as a local module alias in scope without importing the module's members unqualified.
- **Selective open (with optional item renaming)**: `open <seg1>[.<seg2>...] { item1, item2 as alias2, ... }` — brings only the named visible declarations/re-exports/child modules into scope (under their original names or `as` aliases). Importing a `union` selectively also brings its variant constructors into unqualified scope. The opening `{` must appear on the same line as the module path; the item list cannot be empty and may span multiple lines with optional trailing comma.
- **Public re-export (`public open ...`)**: Any of the three forms above prefixed with `public` (`public open a.b`, `public open a.b as alias`, `public open a.b { X, Y as Z }`). Valid **only** at module scope (file-level modules, `<entry>`, and inline `module { ... }` blocks); forbidden inside function/method bodies (`publicOpenNotAllowedInScope`) and inside `where` modules (`whereDeclNotAllowed`). `private open` and `fileprivate open` are syntax errors.

### Formal EBNF

```ebnf
source_file          ::= leading_trivia file_module_header? top_item_list_opt

file_module_header   ::= ( "public" | "private" | "fileprivate" )? "module" inline_spaces dotted_module_path
dotted_module_path   ::= ident ( "." ident )*

nested_module_decl   ::= ( "public" | "private" | "fileprivate" )? "module" inline_spaces dotted_module_path
                         inline_spaces_opt "{" module_item_list_opt "}"

open_decl            ::= "public"? "open" inline_spaces dotted_module_path open_modifier_opt
open_modifier_opt    ::= ( inline_spaces "as" inline_spaces ident )
                       | ( inline_spaces_opt "{" spaces_opt open_item ( "," spaces_opt open_item )* ","? spaces_opt "}" )
open_item            ::= ident ( inline_spaces "as" inline_spaces ident )?

module_item_list_opt ::= sep_opt ( module_item ( sep module_item )* sep_opt )?

module_item          ::= nested_module_decl
                       | open_decl
                       | func_decl
                       | comptime_func_decl
                       | module_let_decl
                       | struct_decl
                       | union_decl
                       | object_decl
                       | synchronized_object_decl
                       | newtype_decl
                       | alias_decl
                       | typespec_decl
                       | comptime_block
```

> [!NOTE]
> `private` on a single-segment `file_module_header` and `fileprivate` on `file_module_header` are accepted by the parser so the compiler can emit dedicated compile-time diagnostics (`privateFileLevelModule`, `fileprivateNotAllowed`). In an entry file (a file without `file_module_header`), `top_item_list_opt` additionally allows top-level `var` declarations (and top-level executable statements in interactive REPL mode).

---

## 4. Files, Directories, Module Merging & Entry Files

### Logical Module Identity & Filenames

Source filenames are strictly an implementation detail:
- A declaration's canonical qualified name is `<module_path>.<DeclarationName>` (or `<DeclarationName>` in the entry file).
- The filename never appears in qualified names, type identities, diagnostics, or `reflect.name(T)` output.
- Declarations may be moved freely across files belonging to the same module without breaking callers.

### Multi-File Merging Rules

Files are assembled into a single logical module tree independent of the order in which source files are passed to the compiler:

1. **Same-Path Merging**: Multiple `.lila` files whose file-level headers declare the exact same dotted path and compatible visibility merge into a single logical module node, combining their `public` and `private` declarations into one shared namespace. (`fileprivate` declarations remain isolated per file contribution.)
2. **Shared Ancestors & Implicit Parent Modules**: Every intermediate segment along a file-level dotted path (`a` in `module a.b`, or `a` and `a.b` in `module a.b.c`) is automatically created as a `public` logical module if it does not already exist. Multiple files declaring sibling or descendant paths (such as `module math.statistics` and `module math.geometry`, with or without a file declaring `module math`) share the same logical parent node (`math`).
3. **File-Level `private` Submodules**:
   - A file-level `private module parent.child` creates (or merges into) `child` with `private` visibility under `parent`, while leaving implicit ancestors (`parent`) `public`.
   - Multiple `.lila` files may declare `private module parent.child` to split a private submodule across files.
   - If one file declares `private module a.b` and another declares `public module a.b` (or an inline `public module b { ... }` inside `a`), compilation fails with `moduleVisibilityConflict`.
4. **File-Level and Inline Nested Module Interaction**:
   - A file-level `module a.b` (implicitly `public`) merges cleanly with an inline `public module b { ... }` declared inside `module a`, provided their declarations do not collide; likewise `private module a.b` merges cleanly with an inline `private module b { ... }` inside `a`.
   - If a file-level module (or any implicit `public` parent segment along it) matches a nested module with mismatched visibility at the same path/segment, compilation fails with `moduleVisibilityConflict`.
   - Declaring two inline `module x { ... }` blocks with the same name—or overlapping dotted inline paths such as `module internal.a { ... }` and `module internal.b { ... }`—inside the same parent module (whether in the same file or across different files contributing to that parent) is a compile-time **duplicate declaration error** (`duplicateDeclaration`), unless they are `fileprivate` inline modules in distinct files.
5. **Duplicate Declarations Across Merged Files**: Because merged files share one logical namespace, declaring two `public` or `private` symbols with the same name across different files of the same module, or giving a declaration the same name as a child module, is a compile-time error (`duplicateDeclaration`). `fileprivate` declarations in distinct files may share names freely, while colliding with a `public`/`private` declaration or child module in the same logical module or another `fileprivate` declaration in the same file remains `duplicateDeclaration`.
6. **Reserved `std` Root & Standard Library Trust Boundary**:
   - All standard library modules in `LilaStandardLibrary/` reside under the top-level `std` namespace (`std.collections`, `std.string`, `std.math`, `std.threads`, etc.).
   - User source files and `<entry>` cannot declare top-level `module std`, `module std.*`, or inline `module std { ... }` at top level (`reservedModuleName`).
   - Files loaded from `LilaStandardLibrary/` are marked `isStdlib = true`, granting exclusive access to compiler/runtime `__*` intrinsics and `__Buffer<T>`. User code attempting to reference `__Buffer<T>` or call any `__*` intrinsic fails with `intrinsicRestrictedToStdlib`.

### Directory-to-Module Mapping

The `module` declaration inside each file is authoritative: the compiler always merges files strictly according to their declared module path.

By convention, a module file's directory path relative to the **compilation root** should match its dotted module path:
- `collection/list.lila` -> `module collection`
- `math/statistics/mean.lila` -> `module math.statistics`
- `LilaStandardLibrary/std/collections/map.lila` -> `module std.collections`

**Compilation Root & Mismatch Warning**:
- For filesystem-backed module files, the compiler determines the compilation root in order:
  1. For standard-library files: `LilaStandardLibrary/`.
  2. For user files: the explicit source directory root passed to the CLI; otherwise the entry file's directory (if present); otherwise the current working directory.
- For each module file located under its compilation root, its relative directory path segments (excluding the filename itself) are compared against the declared module path segments.
- If they differ (for example, `math/helpers/mean.lila` declaring `module math.statistics`), the compiler emits a **compile-time warning** (`directoryModuleMismatch`) and continues compiling using the declared module path.
- In-memory or synthetic sources (such as REPL buffers or test-harness inputs without filesystem paths) are exempt from directory-mismatch warnings.

### Entry File & Entry Point (`func main`)

- A source file with **no** file-level `module` declaration is treated as the **entry file**, forming an anonymous private `<entry>` root module.
- At most **one** entry file is permitted per compilation (`multipleEntryFiles`).
- **Execution (`lila run`)**: Requires an entry file (`noEntryFile`) that defines `func main()` directly in `<entry>` (`missingEntryPoint`). `main` cannot be an alias, `let`/`var`, type, or imported via `open` (`invalidEntryPoint`).
- **Library Checking (`lila check`)**: Does not require an entry file, enabling library modules to be type-checked standalone.
- **Entry-Only Constructs**: Top-level mutable `var` globals are permitted only in `<entry>`. Inline `module name { ... }` blocks in `<entry>` belong to `<entry>` and are visible to `<entry>` and its descendants.

---

## 5. Name Resolution, Qualified Access & `open`

### Qualified Access

Any visible declaration in a module may be accessed via its dotted path without `open`:
- Values and functions: `collection.defaultCapacity()`, `math.piApprox`
- Generic functions: `math.statistics.scale<Float>(x, 2.0)`
- Types and constructors: `collection.List(items: [1, 2, 3])`, `collection.List<Int>`, `math.statistics.NormalDistribution`
- Union variants: `math.statistics.Status.Ready`, `math.statistics.Result<Int, String>.Ok(1)`
- Associated type projections: `collection.Buffer.Element`

### Modules Are Not Values or Types

Because modules exist solely at compile time:
- Referencing a module where an expression/value is expected (e.g., `let m := math`) is a compile-time error (`moduleUsedAsValue`).
- Referencing a module where a type or typespec is expected (e.g., `let x: math := 1`) is a compile-time error (`moduleUsedAsType`).

### `open` Semantics

`open <module_path>[modifier]` brings visible declarations, re-exports, or a module alias into scope according to its form:

- **No Visibility Elevation**: `open` never grants access to `private` or `fileprivate` declarations of the opened module or to `private`/`fileprivate` child modules.
- **Module Target Required**: The path in `open` must resolve to a visible module (`invalidOpenPath` if missing or if any intermediate/final segment names a type or non-module declaration such as `open std.collections.Array`; `inaccessibleModule` if inaccessible).
- **Non-Transitive by Default (`open`), Explicit Re-Export via `public open`**:
  - Plain `open b` is non-transitive: a third module executing `open a` does **not** gain access to `b`'s declarations.
  - `public open` at module scope **explicitly re-exports** the opened declarations, submodules, or module alias as part of the enclosing module's `public` export surface:
    - `public open M { A, B as C }` exports `A` and `C` on the enclosing module (accessible both via `Enclosing.A` / `Enclosing.C` and via `open Enclosing`).
    - `public open M` exports all currently visible `public` declarations, re-exports, and `public` child modules of `M` on the enclosing module.
    - `public open M as Alias` exports `Alias` as a `public` module member of the enclosing module (`Enclosing.Alias.foo()`).
    - Re-exports preserve original canonical identity (types, generic definitions, union variants, `comptime func`s, and constants remain identical, not distinct types).
    - Re-exported items must have effective visibility at least as wide as the re-exporting module (`publicSignatureExposesLessVisibleType` otherwise), cannot collide with the module's own declarations or other re-exports (`duplicateDeclaration`), and cannot form re-export cycles (`circularReexport`).
- **Selective `open` Validation**:
  - Each item in `open M { a, b as c }` must exist as a visible declaration, re-export, or child module of `M` (`invalidOpenItem` if missing, `inaccessibleDeclaration`/`inaccessibleModule` if inaccessible).
  - Selectively importing a `union` also brings its variant constructors into unqualified scope (without needing to list variants individually).
- **Module Aliasing (`open M as Alias`)**:
  - `Alias` resolves as a module in both expression position (`Alias.fn()`) and type position (`Alias.Type`), and follows the same lexical/file scope as any `open`.
  - Unlike ordinary modules, `open` paths themselves resolve strictly through the lexical module hierarchy—never through another `open` or module alias (`invalidOpenPath`).
- **File-Scoped `open` in Multi-File Modules**:
  - A file-level `open` in a module file applies **only to that source file** (order-independently across all declarations in that file and inside inline nested `module { ... }` blocks declared in that same file).
  - A file-level `open` does **not** leak into other `.lila` files contributing to the same logical module, nor into separate files declaring child modules. (A `public open` still adds its exported items to the module's external export surface.)
  - An `open` inside an inline nested `module inner { ... }` applies to `inner` and its inline nested submodules within that file only.
  - A block-scoped `open` inside a function, method, `init`, `deinit`, `operator`, or control-flow block applies from its statement position until the end of that lexical block.
  - An `open` inside a `where` module applies strictly within that `where` module.
- **Lazy Ambiguity Detection**: Opening two modules that both export a symbol `x` (or selectively importing two colliding names) is permitted as long as `x` is not referenced unqualified. Referencing an ambiguous unqualified `x` is a compile-time error (`ambiguousName`), except when all colliding candidates are union variants and can be disambiguated by expected type. Within the same module/file scope tier, a module's own declaration and an `open`ed declaration of the same name are likewise ambiguous when referenced unqualified (use qualified access or selective renaming to disambiguate).

### Auto-Opened `std.prelude`

If `std.prelude` exists in the loaded standard library, it is automatically opened at the **lowest-precedence lookup tier**:
- All `public` declarations and `public open` re-exports in `std.prelude` (such as `Array`, `FixedArray`, `assert`, `assertEq`, `panic`) are available unqualified everywhere without an explicit `open std.prelude`.
- Any user local variable, parameter, module declaration, explicit `open`, or top-level module name takes precedence over `std.prelude` and shadows it cleanly with **no** `ambiguousName` or `nameShadowsModule` diagnostic.

### Lexical Lookup Order & Shadowing

Name resolution distinguishes **expression/value position** from **type position**:

1. **Expression / Value Lookup** (innermost to outermost; stops at the first tier producing at least one match):
   1. **Local scopes** (innermost to outermost): local `let`/`var` bindings, function/method parameters, `comptime` parameters, `for` loop variables, `match` pattern bindings, local `func` declarations, `where` module declarations, and block-scoped `open`s (including selective items and module aliases).
   2. **Enclosing modules** (innermost to outermost): the module's own visible declarations (including `fileprivate` declarations belonging to the current file, across all merged files for `private`/`public`), visible child modules, visible re-exports, visible union variants, and the enclosing file's or inline module's `open`s.
   3. **Top-level modules** (user top-level modules and `std`).
   4. **Implicit `std.prelude` tier**: `std.prelude`'s `public` declarations, `public open` re-exports, and union variants.

2. **Local Shadowing of Module Names**:
   - Local variables, parameters, `comptime` parameters, `for` loop variables, `match` bindings, and local `func`s inside a callable body **may** share the name of a visible module (e.g., `let math := 5` or `func inspect(collection: collection.List<Int>)`).
   - In **expression/value position**, the local binding shadows the module name within its lexical scope.
   - In **type position** (parameter/return/field/variable type annotations, generic type arguments, `implements`, `newtype`/`alias` targets, and `open`), local value bindings are ignored so module-qualified types such as `collection.List<Int>` continue to resolve unambiguously to the module. Active generic type parameters and associated types still take precedence in type position.

3. **Module-Scope Name Collisions (Forbidden)**:
   - A module cannot declare both a symbol and a child module with the same name (`duplicateDeclaration`).
   - A nested module cannot share the name of any enclosing ancestor module (`nameShadowsModule`).
   - A module-level declaration or nested module cannot shadow any *other* lexically visible module (`nameShadowsModule`), ensuring qualified module paths remain unambiguous at module level. However, a module-level declaration *may* share the leaf name of its own directly enclosing module (e.g., `std.assert.assert`).
   - Built-in type names (`Int`, `String`, `Bool`, etc.) and built-in typespec names (`Number`, `Equatable`, etc.) cannot be used as module segment names or declaration names (`cannotRedefineBuiltInType`, `cannotRedefineBuiltInTypespec`).

---

## 6. Visibility, Hierarchical Privacy & Effective Visibility

### Visibility Levels

Module-level declarations and inline modules support three visibility levels:
- `fileprivate` (visible only within the single `.lila` source file that declares it—including inline nested modules and `where` modules in that file)
- `private` (default for module declarations and inline nested modules; visible to the owning logical module across all its merged files and to all descendant modules)
- `public` (default and required for single-segment file-level module headers; visible wherever the owning module is visible)

There is no package-wide `internal` visibility level in this version.

### Hierarchical & File-Scoped Privacy Rules

Access control operates on the **logical module tree**, refined by source file identity for `fileprivate`:

| Viewer Relationship to Owner | Access to `fileprivate` | Access to `private` | Access to `public` |
|---|---|---|---|
| **Same physical file** (same module or inline descendant) | Allowed | Allowed | Allowed |
| **Sibling file of same logical module** | Forbidden | Allowed | Allowed |
| **Separate file-backed descendant (`parent.child`)** | Forbidden | Allowed | Allowed |
| **Parent module** accessing child module | Forbidden | Forbidden | Allowed |
| **Sibling module** (when sibling module is visible) | Forbidden | Forbidden | Allowed |
| **Unrelated module** (only when entire ancestor chain is `public`) | Forbidden | Forbidden | Allowed |

- Accessing a `private` or `fileprivate` module from outside its allowed scope produces `inaccessibleModule`.
- Accessing a `private` or `fileprivate` declaration from outside its allowed scope produces `inaccessibleDeclaration`.
- `open` and `public open` never grant access to declarations or modules the viewer could not otherwise access.
- `fileprivate` is forbidden on file-level `module` headers, `object` members, `typespec` requirements, `struct` fields, function-local declarations, and `where` declarations (`fileprivateNotAllowed`).

### Effective Visibility & Public Signature Non-Leakage

Every module node and declaration has an **effective visibility**:
- `<root>` has effective visibility `programWide`.
- `<entry>` has effective visibility `restrictedTo(<entry>)`.
- A child module with visibility `fileprivate` in file `F` of parent `P` has `restrictedToFile(F, P)`.
- A child module with visibility `private` in parent `P` has `restrictedTo(P)`; a child module with visibility `public` inherits `P`'s effective visibility.
- A `fileprivate` declaration in file `F` of module `M` has `restrictedToFile(F, M)`.
- A `private` declaration in module `M` has `restrictedTo(M)`; a `public` declaration in `M` inherits `M`'s effective visibility.

Effective visibility `A` is **at least as wide as** `B` iff:
- `A == programWide`, or
- `A == restrictedTo(mA)` and `B == restrictedTo(mB)` where `mB` is `mA` or a descendant of `mA`, or
- `A == restrictedTo(mA)` and `B == restrictedToFile(_, mB)` where `mB` is `mA` or a descendant of `mA`, or
- `A == restrictedToFile(fA, _)` and `B == restrictedToFile(fB, _)` where `fA == fB`.

**Signature Non-Leakage Rule**:
A declaration's external signature—as well as any `public open` re-export—must never reference any type, typespec, aliased target, or re-exported symbol whose effective visibility is strictly narrower than the declaration's own effective visibility (`publicSignatureExposesLessVisibleType`). This applies to:
- `func` and `comptime func` parameter types, generic constraints, and return types
- `let` constant types (explicit or inferred)
- `struct` field types and `implements` conformances
- `union` variant field types and `implements` conformances
- `public` `object` / `synchronized object` `public` fields, `public` method signatures, `public func init` parameters, `public` `operator` signatures, associated type bindings, and `implements` conformances
- `typespec` member requirements and constraints
- `newtype` underlying type and conformances
- `alias` target

```lila
module outer {
    struct ParentPrivate { x: Int }

    module inner {
        // Allowed: `inner` is private to `outer`, so `public func make` has effective
        // visibility `outer`, matching `ParentPrivate`.
        public func make() -> ParentPrivate = ParentPrivate(x: 42)
    }
}

module api
struct Hidden { x: Int }
// Compile error: `api.leak` is program-wide `public`, but exposes `api.Hidden` (`private` to `api`)
public func leak() -> Hidden = Hidden(x: 1)
```

### Interaction with `object` Member Visibility

Module visibility controls access to an `object` or `synchronized object` type itself, while member visibility inside the object follows standard LILA object rules:
- `private` members of an `object` remain **type-scoped** (accessible only inside methods, `init`, and `operator`s of that `object` type—never to sibling functions in the same module).
- `isolated` fields remain **per-instance** (`self`-only).
- `public` members are accessible wherever the `object` type itself is visible.

---

## 7. Forward References, Permitted Declarations & Module Constants

### Forward & Cross-File References

All declarations and nested modules within a logical module tree are collected before expressions and implementations are resolved. Consequently:
- Functions, types, objects, typespecs, aliases, and nested modules may refer to declarations and submodules defined **later in the same file** or in **other files** (within the same module or across modules).
- Mutual recursion across files and across modules requires no forward declarations or header files.

### Permitted & Forbidden Module Items

- **Permitted inside named modules**: `func`, `comptime func`, `let` (compile-time constant), `struct`, `union`, `object`, `synchronized object`, `newtype`, `alias`, `typespec`, `sealed typespec`, `comptime { ... }`, `open`, and inline `module { ... }`.
- **Forbidden inside named modules**:
  - Mutable `var` declarations (`moduleLevelVarNotSupported`).
  - Executable runtime statements (`if`, `while`, `for`, `match`, `return`, `break`, `continue`, assignments, `print`/`println`, bare expressions — `invalidTopLevelStatement`).
  - Braceless file-level `module` headers inside blocks.

### Module-Level `let` Constants

- Module-level `let` declarations are compile-time constants evaluated at compile time (initializers must be valid `comptime` expressions without runtime side effects).
- Dependencies among module-level `let` constants—including indirect dependencies through helper functions across files or modules—are ordered topologically across the entire program.
- Direct or indirect circular dependencies among module constants produce a compile-time error (`circularConstant`).
- Entry-file (`<entry>`) top-level `let` and `var` bindings remain runtime globals evaluated in declaration order prior to `main()`.

---

## 8. Naming Conventions

The preferred LILA naming convention visually separates namespaces and physical paths from types and value declarations:

| Element | Convention | Example |
|---|---|---|
| Modules | `lowercase_snake_case` | `math.statistics` |
| Directories | `lowercase_snake_case` | `statistics/` |
| Files | `lowercase_snake_case` | `mean.lila` |
| Types (`struct`, `union`, `newtype`, `alias`, `typespec`) | `PascalCase` | `NormalDistribution` |
| Objects (`object`, `synchronized object`) | `PascalCase` | `DatabaseConnection` |
| Functions | `camelCase` | `calculateMean` |
| Variables & Parameters | `camelCase` | `numbers` |

- **Style Guideline Only**: Identifier casing is **not** compiler-enforced; the compiler accepts any valid identifier regardless of case and treats all identifiers as case-sensitive.
- **Standard Library Layout**: All standard library modules reside under `LilaStandardLibrary/std/` using `lowercase_snake_case` directories and filenames (`std/collections/array.lila`, `std/threads/threads.lila`, etc.).

---

## 9. Interaction with `where` Modules, `comptime`, Reflection & REPL

### Function-Associated `where` Modules

As specified in [WHERE_MODULES.md](file:///home/loa/Src/Lila/Specifications/WHERE_MODULES.md):
- A `where` module attached to a callable inside a logical module inherits the enclosing module's visibility context and can access `private` declarations of the enclosing module and its ancestors.
- `open` directives inside a `where` module apply solely within that `where` module and never leak into the enclosing callable or surrounding module/file.
- Named `module` declarations (both file-level and braced) are forbidden inside `where`.

### `comptime` & Read-Only Reflection (`reflect.*`)

- `reflect.name(T)` returns the canonical logical qualified name (e.g., `"collection.List"`, `"math.statistics.NormalDistribution"`, or `"Local"` for an entry-file type), completely independent of source filenames.
- `reflect.fields`, `reflect.params`, `reflect.args`, `reflect.annotations`, and other compile-time reflection queries operate uniformly on qualified and `open`ed module declarations.
- `comptime { ... }` blocks inside modules execute at compile time with full access to the enclosing module's visible declarations and file-scoped `open`s.

### Interactive REPL

- The REPL executes statements in the `<entry>` module context.
- Inline `module name { ... }` declarations and `open <path>` directives are supported interactively across REPL turns.
- File-level braceless `module <path>` headers are rejected in the REPL (`invalidTopLevelStatement`).

---

## 10. Compiler Architecture, Source Discovery & Relationship to Packages

### Compilation Pipeline

The compiler maintains a logical module tree completely independent of individual physical files:

1. **Discover Source Files**: Collect explicit `.lila` file inputs, recursively discover `.lila` files inside directory paths passed to the CLI, and recursively discover `.lila` files inside `LilaStandardLibrary/`.
2. **Parse & Partition**: Parse each file (with stdlib parse caching); classify files with a leading file-level `module` header as module contributions, and at most one file without a header as the `<entry>` file.
3. **Validate Directory Alignment**: For filesystem-backed module files under their compilation root (including `LilaStandardLibrary/`), compare the relative directory path against the declared module path and emit `directoryModuleMismatch` warnings where they differ.
4. **Build Logical Module Tree**:
   - Reject user declarations of the reserved `std` namespace (`reservedModuleName`), single-segment `private` file headers (`privateFileLevelModule`), and `fileprivate` file headers (`fileprivateNotAllowed`).
   - Register all file-level module paths, creating implicit `public` parent modules as needed, supporting file-level `private module parent.child`, and merging multi-file contributions into shared `LilaModuleNode`s.
   - Collect inline nested `module { ... }` blocks and all declarations per node (isolating `fileprivate` declarations and `fileprivate` inline submodules by file), checking visibility conflicts, duplicate declarations across merged files, duplicate inline module blocks, and module-level name collisions.
   - Record file-level `open` / `public open` directives **per file contribution** rather than merging them across sibling files.
5. **Resolve `public open` Re-Exports & `open` Directives**:
   - Resolve `public open` re-exports iteratively to a fixed point strictly through the lexical module tree, validating effective visibility and rejecting cycles.
   - Resolve remaining `open` directives (whole-module, selective, and module-alias forms) strictly against the completed logical module tree.
6. **Lower, Resolve Names & Prune Unused Stdlib**:
   - Rewrite all visible references to canonical qualified names (honoring file-scoped `open`s, selective imports, module aliases, re-exports, local shadowing, and the low-precedence `std.prelude` fallback), enforce effective-visibility signature rules, and topologically sort module-level `let` constants.
   - Prune standard-library declarations unreachable from user roots (except in standalone stdlib `lila check` or interactive REPL) before type checking and IR lowering.
7. **Check & Lower**: Run type checking (gating `__Buffer<T>` and `__*` intrinsics to `isStdlib` modules), typespec checking, pointer/isolation checking, side-effect and purity checking, synchronized-object deadlock analysis, `comptime` evaluation, generic monomorphization, and IR/bytecode lowering.

### Relationship with Packages

Modules, files, directories, and packages have distinct responsibilities:

| Concept | Responsibility |
|---|---|
| **Module** | Language-level logical namespace and hierarchical visibility boundary |
| **Source file (`.lila`)** | Physical storage unit for implementation declarations (and boundary for `fileprivate`) |
| **Directory** | Organizes source files on disk and corresponds by convention to the module hierarchy |
| **Package** | Future higher-level unit for compilation boundaries, dependency management, and distribution |

---

## 11. Design Note: Alternatives to `fileprivate` (For Future Reconsideration)

Because LILA's core principle is that *"modules organize names; files organize implementation"*, adding `fileprivate` introduces a deliberate physical-file boundary into visibility. It is adopted in this version so multi-file modules (like `std.collections` split across `array.lila`, `map.lila`, `set.lila`, and `deque.lila`) can keep small per-file helpers (`nextCapacity`, `slotIndex`, `MapSlot`) local without name collisions or boilerplate.

Should LILA later wish to eliminate file-scoped visibility entirely, three clean alternatives exist:

1. **Submodule-per-file + `public open` Re-Exports** *(purest logical-tree alternative)*:
   - Each physical file declares its own private submodule (`private module std.collections.map_impl`), and the parent module (`std.collections`) uses `public open std.collections.map_impl { Map, Entry }` to form the public API.
   - *Pros*: Visibility depends strictly on the logical module tree—splitting or merging files never changes visibility semantics, and `fileprivate` keyword disappears.
   - *Cons*: Forces every internal file to invent a submodule name and boilerplate re-export list, and requires `private` shared helpers in `std.collections` to either be duplicated or moved to a separate shared parent/helper module.
2. **Module-Scoped `private` + `where` Modules** *(minimalist alternative)*:
   - Keep only `public` and `private`. Helpers used by a single function live in that function's `where` module; helpers shared by multiple functions in one file use distinct module-scoped `private` names (e.g., `mapNextCapacity`, `arrayNextCapacity`).
   - *Pros*: Smallest language surface area and simplest mental model.
   - *Cons*: Pollutes the shared module-private namespace in large multi-file modules, and creates friction when two sibling methods or two free functions in one file want a shared helper (since `where` attaches to a single callable, not a file or `object`).
3. **File-Local Anonymous or Scoped Inline `module` Blocks**:
   - Wrap file-local helpers in a file-scoped `module { ... }` or `private module _file { ... }` block.
   - *Pros*: No extra visibility keyword.
   - *Cons*: Adds an indentation level around declarations and still requires disambiguating block names across sibling files unless anonymous file blocks exist.

`fileprivate` is retained for now as the most pragmatic ergonomics/simplicity balance for multi-file modules, and may be revisited if LILA moves toward submodule-per-file conventions or package-level `internal` visibility.

---

## 12. Future Extensions (Non-Normative)

The following features are intentionally deferred beyond this specification:

1. **Packages & `internal` Visibility**: Package manifests, external dependencies, versioning, and package-internal visibility distinct from module `private`/`public`.
2. **Wildcard & Exclusion Filters in `open`**: e.g. `open std.math hiding { sin, cos }` if needed for large namespaces.

---

## 13. Diagnostics Summary

| Condition | Kind |
|---|---|
| Module file's relative directory path differs from its declared `module` path (`directoryModuleMismatch`) | **Warning** |
| Opening `{` of inline `module` or selective `open` placed on a different line | Parse Error |
| Braceless file-level `module` header appears after other statements or inside a block/module | Parse Error |
| Invalid or malformed dotted module path, or empty selective `open M {}` | Parse Error |
| `private open` or `fileprivate open` | Parse Error |
| User code declares `module std`, `module std.*`, or top-level inline `module std { ... }` (`reservedModuleName`) | Compile Error |
| Single-segment `private` modifier on a file-level module declaration (`privateFileLevelModule`) | Compile Error |
| `fileprivate` on a file-level module header, `object` member, `typespec`, `struct`, `where`, or function-local declaration (`fileprivateNotAllowed`) | Compile Error |
| File-level `module` path (or implicit parent) conflicts with a nested module's visibility (`moduleVisibilityConflict`) | Compile Error |
| Duplicate declaration name across files of the same module, duplicate inline `module { ... }`, or colliding `public open` re-export (`duplicateDeclaration`) | Compile Error |
| Multiple entry files without file-level `module` headers (`multipleEntryFiles`) | Compile Error |
| Missing entry file on `lila run` (`noEntryFile`), missing `func main()`, or invalid `main` declaration (`missingEntryPoint`, `invalidEntryPoint`) | Compile Error |
| `module` declared inside a function/method body (`moduleInsideFunction`) or `where` module (`whereDeclNotAllowed`) | Compile Error |
| `public open` used inside a function/method body (`publicOpenNotAllowedInScope`) or `where` module (`whereDeclNotAllowed`) | Compile Error |
| Circular `public open` re-export chain (`circularReexport`) | Compile Error |
| Mutable `var` or executable statement at top level of a named module (`moduleLevelVarNotSupported`, `invalidTopLevelStatement`) | Compile Error |
| Module segment or declaration redefines a built-in type or built-in typespec (`cannotRedefineBuiltInType`, `cannotRedefineBuiltInTypespec`) | Compile Error |
| Module-level declaration or nested module shadows a lexically visible or ancestor module (`nameShadowsModule`) | Compile Error |
| `open` path does not resolve to a module (e.g., `open std.collections.Array`) or relies on another `open`/alias (`invalidOpenPath`) | Compile Error |
| Selective `open M { item }` names a nonexistent item in `M` (`invalidOpenItem`) | Compile Error |
| Accessing or `open`ing a `private`/`fileprivate` module or accessing a `private`/`fileprivate` declaration from outside its allowed scope (`inaccessibleModule`, `inaccessibleDeclaration`) | Compile Error |
| Public/private signature or `public open` re-export exposes a declaration with narrower effective visibility (`publicSignatureExposesLessVisibleType`) | Compile Error |
| User code (outside `isStdlib` standard library) uses `__Buffer<T>` or calls a `__*` compiler intrinsic (`intrinsicRestrictedToStdlib`) | Compile Error |
| Unqualified reference matches multiple ambiguous declarations across `open`ed/enclosing scopes (`ambiguousName`) | Compile Error |
| Module name or module alias used where a value or type is expected (`moduleUsedAsValue`, `moduleUsedAsType`) | Compile Error |
| Circular dependency among module-level `let` constants (`circularConstant`) or non-comptime-evaluable constant initializer | Compile Error |
