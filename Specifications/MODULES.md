# Module System (`module`, `open`)

**Updated: 30 November 2026 — Normative Language Specification**

LILA modules are **compile-time namespaces** used to organize declarations and control access to them. A module has no runtime identity, storage, instantiation, allocation, or initialization, and exists independently of physical source files. The central principle of the module system is:

**Modules organize names; files organize implementation.**

---

## 1. Overview & Design Principles

LILA combines F#-like module ergonomics with Rust-like hierarchical privacy while allowing multiple physical `.lila` source files to contribute to a single logical module.

A LILA module:
- Has **zero runtime representation** (no runtime module objects, dispatch tables, or module initialization order).
- Organizes functions, compile-time constants (`let`), `struct`s, `union`s, `object`s, `synchronized object`s, `newtype`s, `alias`es, `typespec`s, `comptime` blocks, and nested submodules.
- Is identified solely by its **logical module path**, never by physical filenames.

### Core Design Principles

1. **One logical module can span multiple files.** Any number of `.lila` files may declare the same `module` path and merge into a single namespace.
2. **Files in the same directory contribute to the same module by convention.** Directory layout mirrors the logical module tree, with warnings emitted when a file's directory diverges from its declared module path.
3. **Subdirectories correspond to nested modules**, addressed with dotted module syntax (`math.statistics`).
4. **Parent modules can exist implicitly** without requiring their own `.lila` source file.
5. **File names do not determine qualified names.** Moving a declaration between files in the same module does not change how callers name or import it.
6. **Module names, directory names, and filenames use `lowercase_snake_case`**; types and objects use `PascalCase`; functions and variables use `camelCase`.
7. **Modules are compile-time namespaces**, never values or types.
8. **Privacy follows the logical module hierarchy**, not physical file boundaries.
9. **`open` is lexically scoped and file-local** in multi-file modules, affecting unqualified name resolution only.
10. **Local bindings may shadow module names** in expression position while preserving module resolution in type position.
11. **The compiler builds a logical module tree independent of individual source files**, separating logical module identity from physical file layout.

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

`module`, `open`, `public`, and `private` are lowercase reserved keywords in LILA.

### Declaration Forms

There are two module declaration forms:

1. **File-Level (Braceless) Module Declaration**: `[public] module <seg1>[.<seg2>...]`
   - Must be the first declaration in the file (only leading whitespace and comments may precede it).
   - Applies to the entire remainder of the file and does **not** use braces.
   - At most one file-level module declaration is permitted per file.
   - Always `public`: omitting visibility defaults to `public`, explicit `public` is allowed and equivalent, and `private` is a compile-time error (`privateFileLevelModule`).
   - Forbidden inside inline `module { ... }` blocks, inside functions, inside `where` modules, and in the interactive REPL.

2. **Inline Nested (Braced) Module Declaration**: `[public | private] module <seg1>[.<seg2>...] { ... }`
   - Uses braces; the opening `{` **must** appear on the same line as `module <path>`. Placing `{` on a subsequent line is a parse error.
   - Defaults to `private` when visibility is omitted.
   - For dotted nested paths (`module a.b { ... }` or `public module a.b { ... }`), the declared visibility applies to **every** segment created by that declaration.
   - May appear alongside other module-level declarations (in a file-level module, entry file, or another inline module) and may nest arbitrarily.
   - Forbidden inside function/method bodies (`moduleInsideFunction`) and inside `where` modules (`whereDeclNotAllowed`).

### `open` Directive

Written `open <seg1>[.<seg2>...]`. Valid at file/module scope, inside inline `module { ... }` declarations, inside `where` modules, and as a block-scoped statement inside function, method, initializer, deinitializer, operator, and control-flow blocks.

### Formal EBNF

```ebnf
source_file          ::= leading_trivia file_module_header? top_item_list_opt

file_module_header   ::= ( "public" | "private" )? "module" inline_spaces dotted_module_path
dotted_module_path   ::= ident ( "." ident )*

nested_module_decl   ::= ( "public" | "private" )? "module" inline_spaces dotted_module_path
                         inline_spaces_opt "{" module_item_list_opt "}"

open_decl            ::= "open" inline_spaces dotted_module_path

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
> `private` on `file_module_header` is accepted by the parser so the compiler can emit a dedicated compile-time diagnostic (`privateFileLevelModule`). In an entry file (a file without `file_module_header`), `top_item_list_opt` additionally allows top-level `var` declarations (and top-level executable statements in interactive REPL mode).

---

## 4. Files, Directories, Module Merging & Entry Files

### Logical Module Identity & Filenames

Source filenames are strictly an implementation detail:
- A declaration's canonical qualified name is `<module_path>.<DeclarationName>` (or `<DeclarationName>` in the entry file).
- The filename never appears in qualified names, type identities, diagnostics, or `reflect.name(T)` output.
- Declarations may be moved freely across files belonging to the same module without breaking callers.

### Multi-File Merging Rules

Files are assembled into a single logical module tree independent of the order in which source files are passed to the compiler:

1. **Same-Path Merging**: Multiple `.lila` files whose file-level headers declare the exact same dotted path merge into a single logical module node, combining their declarations into one shared namespace.
2. **Shared Ancestors & Implicit Parent Modules**: Every intermediate segment along a file-level dotted path (`a` in `module a.b`, or `a` and `a.b` in `module a.b.c`) is automatically created as a `public` logical module if it does not already exist. Multiple files declaring sibling or descendant paths (such as `module math.statistics` and `module math.geometry`, with or without a file declaring `module math`) share the same logical parent node (`math`).
3. **File-Level and Inline Nested Module Interaction**:
   - A file-level `module a.b` (implicitly `public`) merges cleanly with an inline `public module b { ... }` declared inside `module a`, provided their declarations do not collide.
   - If a file-level `module a.b` (or any implicit `public` parent segment along it) matches an inline `private` module at the same path/segment, compilation fails with a **visibility conflict error**.
   - Declaring two inline `module x { ... }` blocks with the same name—or overlapping dotted inline paths such as `module internal.a { ... }` and `module internal.b { ... }`—inside the same parent module (whether in the same file or across different files contributing to that parent) is a compile-time **duplicate declaration error** (`duplicateDeclaration`).
4. **Duplicate Declarations Across Merged Files**: Because merged files share one logical namespace, declaring two symbols with the same name across different files of the same module (even if both are `private`), or giving a declaration the same name as a child module, is a compile-time error (`duplicateDeclaration`).

### Directory-to-Module Mapping

The `module` declaration inside each file is authoritative: the compiler always merges files strictly according to their declared module path.

By convention, a module file's directory path relative to the **compilation root** should match its dotted module path:
- `collection/list.lila` -> `module collection`
- `math/statistics/mean.lila` -> `module math.statistics`

**Compilation Root & Mismatch Warning**:
- For filesystem-backed module files, the compiler determines the compilation root in order:
  1. The explicit source directory root passed to the CLI (or `LilaStandardLibrary/` for standard-library files); otherwise
  2. The entry file's directory, if an entry file is present; otherwise
  3. The current working directory.
- For each module file located under the compilation root, its relative directory path segments (excluding the filename itself) are compared against the declared module path segments.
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

`open <module_path>` brings the **visible** declarations and visible child modules of the target module into unqualified scope:

- **No Visibility Elevation**: `open` never grants access to `private` declarations of the opened module or to `private` child modules.
- **Module Target Required**: The path in `open` must resolve to a visible module (`invalidOpenPath` if missing or if any intermediate/final segment names a type or non-module declaration such as `open collection.List`; `inaccessibleModule` if inaccessible).
- **Non-Transitive**: If `a` executes `open b`, a third module that executes `open a` does **not** gain access to `b`'s declarations.
- **Strict Hierarchy Path Resolution**: The target path of `open a.b` resolves strictly through lexically enclosing modules and top-level modules—never through another `open` directive.
- **File-Scoped `open` in Multi-File Modules**:
  - A file-level `open` in a module file applies **only to that source file** (order-independently across all declarations in that file and inside inline nested `module { ... }` blocks declared in that same file).
  - A file-level `open` does **not** leak into other `.lila` files contributing to the same logical module, nor into separate files declaring child modules.
  - An `open` inside an inline nested `module inner { ... }` applies to `inner` and its inline nested submodules within that file only.
  - A block-scoped `open` inside a function, method, `init`, `deinit`, `operator`, or control-flow block applies from its statement position until the end of that lexical block.
  - An `open` inside a `where` module applies strictly within that `where` module.
- **Lazy Ambiguity Detection**: Opening two modules that both export a symbol `x` is permitted as long as `x` is not referenced unqualified. Referencing an ambiguous unqualified `x` is a compile-time error (`ambiguousName`), except when all colliding candidates are union variants and can be disambiguated by expected type. Within the same module/file scope tier, a module's own declaration and an `open`ed declaration of the same name are likewise ambiguous when referenced unqualified (use qualified access to disambiguate).

### Lexical Lookup Order & Shadowing

Name resolution distinguishes **expression/value position** from **type position**:

1. **Expression / Value Lookup** (innermost to outermost; stops at the first tier producing at least one match):
   1. **Local scopes** (innermost to outermost): local `let`/`var` bindings, function/method parameters, `comptime` parameters, `for` loop variables, `match` pattern bindings, local `func` declarations, `where` module declarations, and block-scoped `open`s.
   2. **Enclosing modules** (innermost to outermost): the module's own visible declarations (across all merged files), visible child modules, visible union variants, and the enclosing file's or inline module's `open`s.
   3. **Top-level modules**.

2. **Local Shadowing of Module Names**:
   - Local variables, parameters, `comptime` parameters, `for` loop variables, `match` bindings, and local `func`s inside a callable body **may** share the name of a visible module (e.g., `let math := 5` or `func inspect(collection: collection.List<Int>)`).
   - In **expression/value position**, the local binding shadows the module name within its lexical scope.
   - In **type position** (parameter/return/field/variable type annotations, generic type arguments, `implements`, `newtype`/`alias` targets, and `open`), local value bindings are ignored so module-qualified types such as `collection.List<Int>` continue to resolve unambiguously to the module. Active generic type parameters and associated types still take precedence in type position.

3. **Module-Scope Name Collisions (Forbidden)**:
   - A module cannot declare both a symbol and a child module with the same name (`duplicateDeclaration`).
   - A nested module cannot share the name of any enclosing ancestor module (`nameShadowsModule`).
   - A module-level declaration or nested module cannot shadow any lexically visible module (`nameShadowsModule`), ensuring qualified module paths remain unambiguous at module level.
   - Built-in type names (`Int`, `String`, `Bool`, etc.) and built-in typespec names (`Number`, `Equatable`, etc.) cannot be used as module segment names or declaration names (`cannotRedefineBuiltInType`, `cannotRedefineBuiltInTypespec`).

---

## 6. Visibility, Hierarchical Privacy & Effective Visibility

### Visibility Levels

Module-level declarations and inline modules support two visibility levels:
- `private` (default for module declarations and inline nested modules)
- `public` (default and required for file-level module headers)

There is no `internal` or package-scoped visibility level in this version.

### Hierarchical Privacy Rules

Access control operates strictly on the **logical module tree**, independent of physical files:

| Viewer Relationship to Owner Module | Access to Owner's `private` | Access to Owner's `public` |
|---|---|---|
| **Same logical module** (same file or merged sibling file) | Allowed | Allowed |
| **Descendant module** (inline nested or file-backed `parent.child`) | Allowed | Allowed |
| **Parent module** accessing child module | Forbidden | Allowed |
| **Sibling module** (when sibling module is visible) | Forbidden | Allowed |
| **Unrelated module** (only when entire ancestor chain is `public`) | Forbidden | Allowed |

- Accessing a `private` module from outside its parent (or sibling/unrelated module) produces `inaccessibleModule`.
- Accessing a `private` declaration from outside its owner and descendants produces `inaccessibleDeclaration`.
- `open` never grants access to declarations or modules the viewer could not otherwise access.

### Effective Visibility & Public Signature Non-Leakage

Every module node and declaration has an **effective visibility**:
- `<root>` has effective visibility `programWide`.
- `<entry>` has effective visibility `restrictedTo(<entry>)`.
- A child module with visibility `private` in parent `P` has `restrictedTo(P)`; a child module with visibility `public` inherits `P`'s effective visibility.
- A `private` declaration in module `M` has `restrictedTo(M)`; a `public` declaration in `M` inherits `M`'s effective visibility.

Effective visibility `A` is **at least as wide as** `B` iff `A == programWide`, or both are `restrictedTo(mA)` and `restrictedTo(mB)` where `mB` is `mA` or a descendant of `mA`.

**Signature Non-Leakage Rule**:
A declaration's external signature must never reference any type, typespec, or aliased target whose effective visibility is strictly narrower than the declaration's own effective visibility (`publicSignatureExposesLessVisibleType`). This applies to:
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
- **Standard Library Note**: Existing standard library modules (`Collections`, `LiThreads`) retain their current names in this specification; migrating them to `lowercase_snake_case` directories is a separate follow-up.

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
2. **Parse & Partition**: Parse each file; classify files with a leading file-level `module` header as module contributions, and at most one file without a header as the `<entry>` file.
3. **Validate Directory Alignment**: For filesystem-backed module files under the compilation root, compare the relative directory path against the declared module path and emit `directoryModuleMismatch` warnings where they differ.
4. **Build Logical Module Tree**:
   - Register all file-level module paths, creating implicit `public` parent modules as needed and merging multi-file contributions into shared `LilaModuleNode`s.
   - Collect inline nested `module { ... }` blocks and all declarations per node, checking visibility conflicts, duplicate declarations across merged files, duplicate inline module blocks, and module-level name collisions.
   - Record file-level `open` directives **per file contribution** rather than merging them across sibling files.
5. **Resolve `open` Directives**: Resolve all `open` paths strictly against the completed logical module tree.
6. **Lower & Resolve Names**: Rewrite all visible references to canonical qualified names (honoring file-scoped `open`s and local shadowing of module names), enforce effective-visibility signature rules, and topologically sort module-level `let` constants.
7. **Check & Lower**: Run type checking, typespec checking, pointer/isolation checking, side-effect and purity checking, synchronized-object deadlock analysis, `comptime` evaluation, generic monomorphization, and IR/bytecode lowering.

### Relationship with Packages

Modules, files, directories, and packages have distinct responsibilities:

| Concept | Responsibility |
|---|---|
| **Module** | Language-level logical namespace and hierarchical visibility boundary |
| **Source file (`.lila`)** | Physical storage unit for implementation declarations |
| **Directory** | Organizes source files on disk and corresponds by convention to the module hierarchy |
| **Package** | Future higher-level unit for compilation boundaries, dependency management, and distribution |

### Reference Implementation Notes

When updating the LILA compiler (`LilaModuleSystem.swift`, `LilaTypeChecker.swift`, `Sources/LilaCLI/main.swift`, `Tests/LilaModuleTests.swift`) to conform to this specification:

1. **Multi-File Merging (`LilaModuleSystem.swift`)**:
   - Replace the `duplicateTopLevelModule` check in `buildModuleTree` with lookup-or-create traversal for every segment of a file-level `module` path, automatically creating missing implicit `public` parent nodes and merging into existing `public` nodes.
   - Store each file's contributions (its `body` statements and its file-level `rawOpens` / `resolvedOpens`) separately per file contribution so `open` remains file-scoped during resolution, while declarations merge into the shared `LilaModuleNode`.
   - Enforce visibility conflict errors if a file-level `public` path/segment collides with an inline `private` module, while continuing to reject duplicate inline `module { ... }` blocks (`duplicateDeclaration`).
2. **Directory-Mismatch Warnings & Recursive Discovery (`LilaModuleSystem.swift`, `LilaCLI/main.swift`, `LilaTypeChecker.swift`)**:
   - Update `loadStandardLibraryParsedFiles` and CLI input handling to recursively enumerate `.lila` files when directory paths are provided.
   - Add a `directoryModuleMismatch` compile warning when a filesystem-backed module file's relative directory segments under the compilation root differ from its declared module path.
3. **Local Shadowing of Module Names (`LilaModuleSystem.swift`)**:
   - Remove `checkLocalBindingDoesNotShadowVisibleModule` rejections for local `let`/`var` bindings, function/method parameters, `for` variables, and `match` bindings (retaining module-collision checks for module-level declarations, nested modules, and built-in names).
   - Ensure expression-position lookup checks local scopes before modules, while type-position resolution (`resolveType`, `resolveGenericTypeArg`, `resolveTypespecExpr`, `resolveConformances`, `resolveOpenPath`) skips local value bindings.

---

## 11. Future Extensions (Non-Normative)

The following features are intentionally deferred beyond this specification:

1. **Selective & Renamed Imports**: Importing specific symbols from a module or binding a local alias to an imported module/symbol.
2. **Packages & `internal` Visibility**: Package manifests, external dependencies, versioning, and package-internal visibility distinct from module `private`/`public`.
3. **Standard Library Reorganization**: Migrating `LilaStandardLibrary/` to `lowercase_snake_case` multi-file module directories (e.g., `collections/`, `li_threads/`) using the same module and package mechanisms as user libraries.

---

## 12. Diagnostics Summary

| Condition | Kind |
|---|---|
| Module file's relative directory path differs from its declared `module` path (`directoryModuleMismatch`) | **Warning** |
| Opening `{` of inline `module` placed on a different line | Parse Error |
| Braceless file-level `module` header appears after other statements or inside a block/module | Parse Error |
| Invalid or malformed dotted module path | Parse Error |
| `private` modifier on a file-level module declaration (`privateFileLevelModule`) | Compile Error |
| File-level `module` path (or implicit parent) conflicts with an inline `private` module | Compile Error |
| Duplicate declaration name across files of the same module, or duplicate inline `module { ... }` in the same parent (`duplicateDeclaration`) | Compile Error |
| Multiple entry files without file-level `module` headers (`multipleEntryFiles`) | Compile Error |
| Missing entry file on `lila run` (`noEntryFile`), missing `func main()`, or invalid `main` declaration (`missingEntryPoint`, `invalidEntryPoint`) | Compile Error |
| `module` declared inside a function/method body (`moduleInsideFunction`) or `where` module (`whereDeclNotAllowed`) | Compile Error |
| Mutable `var` or executable statement at top level of a named module (`moduleLevelVarNotSupported`, `invalidTopLevelStatement`) | Compile Error |
| Module segment or declaration redefines a built-in type or built-in typespec (`cannotRedefineBuiltInType`, `cannotRedefineBuiltInTypespec`) | Compile Error |
| Module-level declaration or nested module shadows a lexically visible or ancestor module (`nameShadowsModule`) | Compile Error |
| `open` path does not resolve to a module (e.g., `open collection.List`) or relies on another `open` (`invalidOpenPath`) | Compile Error |
| Accessing or `open`ing a `private` module or accessing a `private` declaration from outside its owner and descendants (`inaccessibleModule`, `inaccessibleDeclaration`) | Compile Error |
| Public-facing signature exposes a declaration with narrower effective visibility (`publicSignatureExposesLessVisibleType`) | Compile Error |
| Unqualified reference matches multiple ambiguous declarations across `open`ed/enclosing scopes (`ambiguousName`) | Compile Error |
| Module name used where a value or type is expected (`moduleUsedAsValue`, `moduleUsedAsType`) | Compile Error |
| Circular dependency among module-level `let` constants (`circularConstant`) or non-comptime-evaluable constant initializer | Compile Error |
