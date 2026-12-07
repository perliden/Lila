# LILA — Pointers, Access and Lifetime

> [!NOTE]
> **Superseded by Milestone 1 Specification:** This legacy document has been superseded by [POINTER_MODEL_AND_OWNERSHIP_V2.md](./POINTER_MODEL_AND_OWNERSHIP_V2.md) (unified `single|multiple|sync` `const|mut` `ptr T`, `view`/`mut` borrows, `take`, `NoDeinit`/`Frozen`, destructive `Optional` extraction, and object-level `where` clauses).


**Language Specification**
**Updated: December 2, 2026** *(revised for current LILA syntax — `fn`, `fn init`, `Optional<T>`, `std.threads.launch`, and unified `LilaVM` execution — with normative conversion tables, exclusivity/escape rules, and diagnostic codes folded in)*

## 1. Design Philosophy

LILA's pointer model is designed to provide explicit control over access, lifetime and cleanup without making ordinary programming unnecessarily complicated.

The central principles are:

- Ordinary variables have single access by default.
- Multiple persistent access paths are explicitly represented using pointer types.
- Access multiplicity, mutability and lifetime are separate concepts.
- Mutability is never implied. Without `mut`, access is read-only.
- An object that is reachable through a non-`mut` `multiple ptr` is immutable for every pointer to it. No mutable alias to it can exist anywhere in the program.
- Memory cleanup should be predictable where possible.
- Persistent multiple mutable access is permitted, but the programmer is responsible for handling its associated risks.
- Temporary local access is currently provided through function parameters, not general-purpose local pointer variables.
- Temporary local multiple mutable access is not currently permitted.
- The language should make common mistakes harder without imposing unnecessary restrictions on valid programs.

The model draws inspiration from C++ smart pointers, particularly `std::unique_ptr` and `std::shared_ptr`, while aiming for simpler and more consistent semantics.

## 2. Ordinary Variables: Single Access by Default

Ordinary variables have single access by default.

For example:

```lila
var message := "Hello!"
```

The variable is not implicitly a pointer. It represents an ordinary value with one access path.

If a function needs temporary access to a value, the function signature can specify the appropriate access mode.

The programmer should not need to explicitly construct a pointer every time a value is passed to another function.

## 3. Pointer Types and Access Modes

LILA distinguishes between persistent pointer types and temporary function-parameter access modes.

This distinction is important: `local ptr` and `local multiple ptr` are currently only available as function parameter modes.

### 3.1 `single ptr`

A `single ptr T` represents one persistent access path to an object of type `T`.

Properties:

- There is only one persistent access path.
- The pointer cannot be copied to create another persistent access path.
- It can be transferred using `takes`.
- Cleanup is deterministic when its lifetime ends, and runs the type's `deinit` if it has one (section 10).
- It can be converted into a `multiple` pointer by transferring it with `takes` (section 7.3).

Conceptually, this is closely modeled on C++'s `std::unique_ptr`.

Example:

```lila
var data: single ptr Data := createData()
```

A `single ptr` is useful when an object needs a dynamically managed lifetime but should still have one clearly identifiable access path.

### 3.2 `multiple ptr`

A `multiple ptr T` represents an object that can have multiple persistent access paths.

Properties:

- The pointer can be copied.
- Multiple variables can access the same object.
- Objects are managed using garbage collection.
- With `multiple mut ptr`, mutations through one access path are visible through the other access paths.
- Without `mut`, the object is immutable for every pointer to it (section 6).

Conceptually, `multiple ptr` behaves much like ordinary pointers or references in languages such as Go, Swift and C#.

It is also related to the general idea behind C++'s `std::shared_ptr`, but its memory-management behavior is different: LILA uses garbage collection rather than reference counting.

Example:

```lila
var first: multiple mut ptr Data := createData()
var second := first
```

Both variables can access the same object.

The existence of multiple access paths does not itself make an object mutable or immutable. Mutability is a separate property.

### 3.3 `local ptr`

A `local ptr T` represents temporary single access to an object.

It is currently available only as a function parameter mode.

Example:

```lila
fn inspect(data: local ptr Data) {
    // Temporary read-only access to data.
}
```

A mutable version is also permitted:

```lila
fn modify(data: local mut ptr Data) {
    // Temporary mutable single access.
}
```

Properties:

- The access is temporary and associated with the function call.
- It cannot escape its permitted local lifetime.
- It does not establish a persistent access path.
- It does not, by itself, guarantee that the underlying object has no other access paths.

A `local ptr` describes the lifetime of the access path, not necessarily the uniqueness of the object. If it is obtained from a `multiple ptr`, other access paths to the same object may still exist.

The compiler may make stronger assumptions about exclusivity only when it can actually prove that the underlying object has no other relevant access paths.

### 3.4 `local multiple ptr`

A `local multiple ptr T` represents temporary multiple access to an object.

It is currently available only as a function parameter mode.

Example:

```lila
fn process(tree: local multiple ptr Tree<T>) {
    var a := tree
    var b := searchSpecificValue(tree)
}
```

Here:

- `tree` is a function parameter with temporary, read-only, multiple access.
- `a` is an inferred local variable. It receives another temporary access path to the same object. Its type cannot be written explicitly (writing a `local` type annotation such as `var a: local multiple ptr ...` is rejected with `LP008`). Only `local multiple ptr` permits inferred local variables (`var a := p` or `let a := p` without a type annotation); copying a `local ptr` into a local variable is rejected with `LP002` because it would create a second single path.
- `b` receives the result of `searchSpecificValue`. Functions return values (for example an `Int`) or persistent pointers to newly allocated objects, never local access.
- These local access paths cannot be used to create persistent access that outlives the permitted lifetime.

A `local multiple ptr` parameter accepts a pointer of any kind to the object, including a `mut` one. It gives the callee a read-only view. It is not a guarantee that the data cannot change during the call, because other mutable access paths may exist.

**Current restriction:** `local multiple ptr` is read-only. A mutable version, such as `local multiple mut ptr` (or `local mut multiple ptr`), is not permitted.

This restriction is intentional. Multiple mutable access is allowed for persistent `multiple ptr` values, but extending that flexibility to temporary local multiple access introduces additional questions about aliasing, lifetime and structural mutation.

Local multiple mutable access may be introduced in a future version, with additional rules and safeguards.

### 3.5 Current distinction and possible future development

The current implementation supports:

| Category | Current availability |
|---|---|
| `single ptr` | General pointer type |
| `multiple ptr` | General pointer type |
| `local ptr` | Function parameter mode; read-only or mutable |
| `local multiple ptr` | Function parameter mode; read-only only |
| `local multiple mut ptr` / `local mut multiple ptr` | Not currently permitted (`LP006`) |

Allowing local pointer modes to be used as ordinary variable types is a separate possible future extension. Inferred local variables derived from a `local multiple ptr` parameter are allowed (section 3.4).

Likewise, allowing local mutable multiple access is a possible future extension, but it requires further design work and additional safeguards.

### 3.6 Spelling, defaults and `let`/`var`

The modifier order is fixed. The canonical order is:

1. `local`, when applicable.
2. `single` or `multiple`, when applicable.
3. `mut`, when applicable.
4. `ptr`.

Any other modifier order is a syntax error, with one intentional diagnostic aid: while `local multiple mut ptr` is the canonical spelling of the forbidden mode, the parser also recognizes `local mut multiple ptr` so it can report the specific `LP006` diagnostic rather than a generic modifier-order syntax error.

**An omitted kind means `single`.** These spellings are equivalent:

| Short form | Full form |
|---|---|
| `ptr Data` | `single ptr Data` |
| `mut ptr Data` | `single mut ptr Data` |

`multiple` is never implied and must always be written. `local ptr` is already single access.

**Pointees are non-pointer types, and `mut` belongs to pointers.** Pointee types cannot themselves be pointer types (there are no pointer-to-pointer types), and `mut` cannot be applied to by-value types (a syntax error).

**Mutability is never implied.** Without `mut`, a pointer is read-only, everywhere a pointer type appears: variables, parameters, result types and fields.

**`let`/`var` and `mut` are independent.** `let` and `var` say whether the variable can be reassigned. `mut` says whether the pointee can be changed. A `let` pointer variable cannot be reassigned or re-initialized, though it may still be transferred with `takes` (ending the binding).

```lila
let registry: multiple mut ptr Registry := Registry()
registry.add(x)                  // mutates the object, never reassigns the variable

var config: multiple ptr Config := loadConfig()
config := loadConfig()           // swaps in a new immutable Config; the old one never changes
```

## 4. Creating Pointers

There is no `new`. `T(...)` constructs an ordinary value of type `T`. When that fresh value initializes a persistent pointer, is assigned to one, is passed to a persistent pointer parameter (including a `takes` parameter, where no marker is written), or is returned as a persistent pointer result, an object is allocated.

In the examples of this document, `Person` is a struct with one public field:

```lila
struct Person { age: Int32 }
```

```lila
var a := Person(age: 30)                         // an ordinary value, not a pointer
var b: single mut ptr Person := Person(age: 30)  // allocates a mutable single object
var c: multiple ptr Person := Person(age: 30)    // allocates an immutable shared object
var d: ptr Person := Person(age: 30)             // same as single ptr Person
```

The kind and the mutability of the new object follow its destination. Allocation is never inferred: `var x := Person(age: 30)` is always an ordinary variable, while `var p := f()` where `f` returns a pointer gives `p` the pointer type returned by `f`.

Only a **fresh value** — specifically a constructor call `T(...)` or the result of a function returning a value type — can become a persistent pointer this way. Anything else (an existing variable, field, or parameter) is not fresh and cannot be used to create a persistent pointer (`LP014`), which prevents silently creating a second persistent access path to an existing variable.

## 5. Mutable Access

Mutability is independent of access multiplicity.

LILA permits multiple mutable access paths for persistent `multiple mut ptr` values.

For example, two variables may both have mutable access to the same object. A mutation through one variable is visible through the other.

This is intentional. LILA does not require exclusive mutable access everywhere.

### 5.1 Read-only and mutable access

The `mut` modifier indicates that an access path permits mutation. Ordinary `var` variables allow mutating their fields, whereas `let` variables are read-only; for pointers, mutability of the pointee is governed by `mut` in the pointer type. Assigning through a read-only path is rejected (`LP003`).

For example:

```lila
fn inspect(data: multiple ptr Data) {
    // Read-only access.
}

fn modify(data: multiple mut ptr Data) {
    // Mutable access.
}
```

Temporary local access follows the current restrictions:

```lila
fn inspect(data: local multiple ptr Data) {
    // Temporary read-only multiple access.
}

fn modify(data: local mut ptr Data) {
    // Temporary mutable single access.
}
```

The following is currently not allowed:

```lila
fn modify(tree: local mut multiple ptr Tree<T>) {
    // Not currently permitted.
}
```

**Call-site `mut` markers:** Passing an argument to a `local mut ptr` or `multiple mut ptr` parameter requires writing `mut expr` at the call site, where `expr` must be a path (a variable or field path, not a temporary or function-call result). Passing a read-only source or a temporary to a `local mut ptr` parameter is rejected (`LP004`). Read-only parameters take no call-site marker; a missing or extra marker is rejected (`LP015`).

A mutable access path can be used where read-only access is sufficient, within the limits given in section 7.1.

A read-only access path cannot be used where mutable access is required.

### 5.2 Multiple mutable access and its risks

Allowing multiple mutable access paths introduces risks that programmers must understand.

These are fundamentally the same kinds of aliasing and invalidation risks encountered in languages such as Go, Swift and C#.

For example, imagine that a function is looking at a collection through a read-only local view, and a call it makes modifies the same collection through another mutable access path.

If the collection reallocates its storage or removes the element being looked at, the first access path might no longer be valid.

The same general problem can occur when:

- A collection changes its internal storage.
- An element is removed.
- A union changes its active variant.
- A pointer field is replaced while another access path is still using the previous object.

LILA deliberately permits persistent multiple mutable access. It does not promise that every combination of mutations is automatically safe.

Under the current model, the programmer is responsible for ensuring that structural changes do not leave other access paths invalid.

Future safety features may help detect or prevent these situations, either statically or at runtime.

### 5.3 Ordinary mutation versus structural mutation

It is useful to distinguish two broad kinds of mutation.

**Ordinary value mutation**

Changes the contents of an existing object without invalidating its structure or existing access paths.

For example:

```lila
data.value := 42
```

Multiple access paths may observe this change.

**Structural mutation**

Changes the structure or storage of an object in a way that might invalidate existing access paths.

Examples include:

- Reallocating a collection.
- Removing an element.
- Changing a union's active variant.
- Replacing a pointer field while another access path is still using the previous object.

Structural mutation requires particular care when multiple access paths exist.

The exact mechanisms for statically verifying or dynamically checking structural mutation remain open for future design.

### 5.4 Future local mutable multiple access

Local mutable multiple access is intentionally excluded from the current language.

It may be introduced later, but should not simply inherit the rules of persistent `multiple mut ptr`.

Before introducing it, LILA should establish additional rules and safeguards addressing questions such as:

- How are aliases created from a local mutable multiple parameter tracked?
- Which structural mutations are permitted while aliases exist?
- How can the compiler or runtime detect invalidated access paths?
- What restrictions are needed to ensure local access does not escape?
- Can useful safety guarantees be provided without imposing universal exclusive mutable access?

The goal should be to support useful programming patterns while making the additional risks manageable.

## 6. The Immutability Guarantee

### 6.1 The guarantee

> Once an object is referred to by a non-`mut` `multiple ptr`, it can never be mutated through any pointer, anywhere in the program.

```lila
let a: multiple ptr Person := newPerson()
```

After this declaration the `Person` is frozen. No `mut` pointer to it exists or can ever come to exist, whether directly or by accident through a function call, a field or a conversion. The guarantee belongs to the object, not to the variable `a`.

It is also the foundation that lets immutable `multiple ptr` values be shared safely in LILA's concurrency model (`std.threads.launch`, originally `LiThread.launch`).

### 6.2 The guarantee is shallow

The guarantee covers the pointee itself, not objects reachable through its fields. If `Person` has a field of type `multiple mut ptr Person`, the object that field points to can still change.

Reading a pointer field through a read-only path yields the pointer exactly as the field is declared, so it is mutable if it was declared `mut`.

Deep immutability is checked separately where it matters. For example, `std.threads.launch` (originally `LiThread.launch`) uses compile-time reflection to check every field of its argument types recursively.

### 6.3 Rules that make the guarantee hold

**Rule 1: where immutable pointers come from.** A non-`mut` `multiple ptr` can only be obtained by:

1. allocation, where the destination (a declaration, an assignment, a parameter or a result type) is a non-`mut` `multiple ptr`. For example, `return Person(age: 30)` in a function whose result type is `multiple ptr Person` allocates an immutable object from the start;
2. copying an existing non-`mut` `multiple ptr`;
3. converting a `single` pointer with `takes` (section 7.3). This is sound because a `single` pointer is the only pointer to its object at that moment.

There is no conversion from a `multiple mut ptr` to a persistent non-`mut` `multiple ptr`, because other mutable pointers to the object may exist.

**Rule 2: what `local multiple ptr` means.** A `local multiple ptr` is a read-only view, not a guarantee (section 3.4). A `local` pointer can never be stored, returned or promoted to a non-`local` pointer, so it cannot be used to create an immutable pointer that bypasses Rule 1.

### 6.4 Object construction and `self`

While a constructor (`fn init`) runs, the object is still mutable. Inside `fn init`, `self` has local access only, for every object regardless of how it will later be pointed to. It cannot be stored, returned, passed to a persistent or `takes` parameter, or captured (`LP005`). The same applies inside `deinit` (where `self` has mutable local access).

This prevents a mutable alias from escaping before the object is frozen, and means that the caller of a constructor can be sure the new object was not quietly handed to anyone else.

### 6.5 Escape routes closed by the language

- **Interior pointers.** There are no persistent pointers to individual fields or elements of an object, so no `mut` pointer to part of a frozen object can exist. Local access to a field path within a call (`x.inner`) is allowed, and its mutability is inherited from the path it was derived from.
- **Interior mutability.** An immutable object has no hidden mutable state. Caches or memoization (including any memoizing `lazy`) must live outside the pointee.
- **Generics.** Instantiating a generic `T` with a pointer type never drops or adds `mut`.
- **Types behind `multiple ptr`.** Structs and objects with `deinit`, types that contain one, and types with `single ptr` fields are not allowed behind `multiple ptr` (section 10).

### 6.6 Outside the guarantee

- **Raw pointers** are not part of the current model. When added, they must be explicitly unsafe and outside this guarantee.
- **FFI** can bypass the guarantee for the same reason.

## 7. Access Compatibility

Access multiplicity and mutability are separate dimensions.

A function's parameter requirements must be compatible with the access provided by the caller.

### 7.1 Mutability compatibility

| Provided access | Requested access | Allowed |
|---|---|---|
| Read-only | Read-only | Yes |
| Read-only | Mutable | No |
| Mutable | Read-only | Yes, within the limits below |
| Mutable | Mutable | Yes, if the access modes are otherwise compatible |

The general rule is that permissions can be narrowed, but not expanded.

This applies independently of whether the access is single or multiple, and whether it is persistent or local.

For example, a caller cannot provide read-only access and have a function request mutable access.

Narrowing has two limits:

- A persistent `multiple mut ptr` never becomes a persistent non-`mut` `multiple ptr`, because that would break the immutability guarantee. It can be passed as a read-only view to a `local ptr` or `local multiple ptr` parameter.
- A `single mut ptr` becomes a read-only `single ptr` only by transfer with `takes` (section 7.4).

The additional restriction on local multiple mutable access still applies: a function cannot request `local multiple mut ptr` (or `local mut multiple ptr`) in the current language.

### 7.2 Multiplicity compatibility and conversion tables

The pointer category also determines what kind of access path a function expects.

A function requiring multiple access cannot simply assume that a single access path can be copied.

Similarly, temporary access cannot be used to create persistent access that outlives its permitted lifetime.

The compiler must ensure that conversions between pointer categories preserve their respective access and lifetime guarantees.

The tables below give the complete conversion rules for parameters, declarations, assignments, and results. The two conversions that change the pointer category or its mutability (`single` to `multiple`, and dropping mutability on `single` pointers) are described further in sections 7.3 and 7.4.

#### Parameter conversions

Rows show what the caller provides; columns show the parameter type (`Y` = allowed, `N` = rejected). Short forms (`ptr`, `mut ptr`) follow the `single` columns.

| Caller has ↓ / Parameter → | `local ptr` | `local mut ptr` | `local multiple ptr` | `multiple ptr` | `multiple mut ptr` | `takes single ptr` | `takes single mut ptr` | by value |
|---|---|---|---|---|---|---|---|---|
| ordinary `var` | Y | Y | Y | N | N | N | N | Y if copyable |
| ordinary `let` | Y | N | Y | N | N | N | N | Y if copyable |
| `single ptr` | Y | N | Y | N | N | Y | N | N |
| `single mut ptr` | Y | Y | Y | N | N | Y | Y | N |
| `multiple ptr` | Y | N | Y | Y | N | N | N | N |
| `multiple mut ptr` | Y | Y | Y | **N** | Y | N | N | N |
| `local ptr` | Y | N | N | N | N | N | N | N |
| `local mut ptr` | Y | Y | N | N | N | N | N | N |
| `local multiple ptr` | Y | N | Y | N | N | N | N | N |

Notes on parameter passing:

- A single path never becomes multiple implicitly: `local ptr` and `local mut ptr` cannot be passed as `local multiple ptr`.
- A `single` pointer never becomes a persistent `multiple` pointer implicitly in a parameter position; the caller converts it first in a declaration (section 7.3) and passes the `multiple` pointer.
- A persistent `multiple mut ptr` reaches read-only code only through `local ptr` or `local multiple ptr` (read-only views), never as a persistent `multiple ptr` (`LP016`).
- Temporary access never becomes persistent: no `local` row is permitted in a persistent or `takes` column (`LP005`).
- Temporaries (such as `inspect(Data(value: 1))`) are allowed for read-only local modes; passing a temporary to `local mut ptr` is rejected (`LP004`). A temporary passed to a `takes` parameter needs no marker (section 9).
- Passing a persistent `multiple` pointer by value copies the path; passing any pointer directly to a by-value parameter is not supported (`LP009`).

#### Declarations, assignments, and results

Where a persistent pointer is initialized, assigned, or returned (with `return`, the destination is the function's result type), `single` sources must use `takes` (without `takes`, copying a `single` pointer is `LP002`):

| Source ↓ / Destination → | `single ptr` | `single mut ptr` | `multiple ptr` | `multiple mut ptr` |
|---|---|---|---|---|
| fresh value | Y | Y | Y | Y |
| `takes` `single ptr` | Y | N (`LP004`) | Y | N (`LP004`) |
| `takes` `single mut ptr` | Y | Y | Y | Y |
| `multiple ptr` (copy) | N (`LP009`) | N (`LP009`) | Y | N (`LP004`) |
| `multiple mut ptr` (copy) | N (`LP009`) | N (`LP009`) | **N (`LP016`)** | Y |
| local access | N (`LP005`) | N (`LP005`) | N (`LP005`) | N (`LP005`) |

- `single` to `multiple` (`takes` into the `multiple` columns) is the **freeze** conversion (section 7.3); the destination pointee type must be allowed behind `multiple ptr` (section 10, otherwise `LP013`).
- `single mut` to `single` drops mutability (section 7.4).
- `multiple` to `single` is never allowed (`LP009`).
- Using `takes` on an ordinary value, a `multiple` pointer, a field, an element, or a temporary is `LP010`.

### 7.3 Conversion from `single` to `multiple`

A `single` pointer can be converted to a `multiple` pointer by transferring it with `takes`:

```lila
var p: single mut ptr Person := Person(age: 30)
p.age := 31                                   // still mutable here

let m: multiple ptr Person := takes p         // frozen and shared
// p can no longer be used
```

The conversion is sound because `single` means exactly one pointer exists. At the moment of conversion no other pointer to the object can exist, so no mutable alias to the object can survive it. The object is moved under garbage-collector management.

Allowed (always with `takes`):

- `single mut ptr` to `multiple ptr` (freeze)
- `single ptr` to `multiple ptr`
- `single mut ptr` to `multiple mut ptr`

Not allowed:

- `single ptr` to `multiple mut ptr`. Conversions never add mutability.
- `multiple` to `single`. Uniqueness cannot be proven.

The converted type must be allowed behind `multiple ptr` (no `deinit`, no `single ptr` fields). The source cannot be `local`.

The conversion is available in declarations, assignments and results. A `takes` parameter must be a `single` pointer, so to pass a shared pointer to a function, convert it first and then pass the `multiple` pointer.

### 7.4 Dropping mutability on `single` pointers

A `single mut ptr` can be converted to a read-only `single ptr` by transferring it with `takes`:

```lila
var p: single mut ptr Person := Person(age: 30)
p.age := 31

let q: single ptr Person := takes p           // read-only from now on
// p can no longer be used
```

The conversion consumes the source, so two pointers to the same `single` object never exist. It is useful for building an object with `mut` and then handing it on read-only, for example as the result of a function.

The reverse, from `single ptr` to `single mut ptr`, is not allowed. Conversions never add mutability. To change a read-only owned object, copy it into a new mutable one.

### 7.5 Local parameter compatibility

Local access modes are function-parameter modes.

When calling a function that requests a local access mode, the compiler establishes the permitted temporary access for the duration of the call.

A local access path cannot be returned or otherwise stored in a way that allows it to outlive that permitted lifetime.

Local access can be passed onward to other functions when their parameter requirements are compatible.

Local multiple access is currently read-only. A mutable local multiple access request is rejected.

## 8. Local Lifetime, Exclusivity, and Escape Rules

Local access is tied to function calls rather than being a general-purpose pointer lifetime mechanism.

The function parameter establishes the temporary access period.

For example:

```lila
fn process(tree: local multiple ptr Tree<T>) {
    var a := tree
    var b := searchSpecificValue(tree)
}
```

The temporary access paths derived from `tree` are valid within the permitted lifetime.

They cannot be used to create persistent access that outlives that lifetime.

A function may pass its local access onward to another function, provided the receiving function's requirements are compatible and the access does not escape its permitted lifetime.

This model avoids requiring programmers to manually manage arbitrary local pointer variables.

The compiler enforces lifetime, aliasing, and escape restrictions statically (modularly per function, using only its own body and the signatures of functions it calls):

- **Path identity.** A path is a root variable plus a field path (`x`, `x.inner`). Two paths *overlap* if one is a prefix of the other. An inferred local variable has the path of its origin (section 3.4). Different persistent pointer variables never statically overlap, even if they happen to point to the same object (no alias analysis is performed between persistent pointers).
- **Argument exclusivity.** In a single call, if two arguments have overlapping paths, every use must be read-only (`local ptr`, `local multiple ptr`, or a by-value copy). Mutable grants (`mut`), transfers (`takes`), and moves count as exclusive: if an exclusive argument overlaps any other argument in the same call, the call is rejected (`LP007`). Thus `f(x, x)` with read-only parameters is valid, whereas `f(x, mut x)`, `f(mut x, mut x)`, and `f(takes p, p)` are rejected.
- **Scoped iteration (`for … in`).** While a `for … in` loop iterates over a path `x`, the loop body cannot use `x` mutably (assign through it, pass `mut x`, call a mutating method on it, or pass `takes x`; `LP007`).
- **Escape rules.** Local access (parameters, inferred local variables, and `self` inside `fn init` or `deinit`) cannot escape: it must not be returned, assigned to a non-local variable or field, passed to a persistent pointer or `takes` parameter, or captured by an escaping closure (`LP005`).

## 9. Transfer Using `takes` and Ordinary Value Semantics

Ordinary variables follow copy semantics for copyable types. A `struct` or `object` type is *non-copyable* if it declares `deinit`, or has any field (transitively) of a `single` pointer type or of a non-copyable type (`Invocation<R>` and `LiThreadHandle<R>` are likewise non-copyable). `single` pointer types themselves are non-copyable; `multiple` pointers and `synchronized object` values are copyable (copying the shared path/reference, not the object). Copying a non-copyable value is rejected (`LP011`): it can only be passed through `local` access modes, or moved by placing it in a `single` pointer and transferring that with `takes`. Passing any pointer directly to a by-value parameter is not supported (`LP009`).

The `takes` keyword is used to transfer a pointer and its associated lifetime responsibility.

**`takes` applies only to whole variables of `single` pointer type** (`single ptr` and `single mut ptr`, including their short forms `ptr` and `mut ptr`). A `multiple` pointer can be copied freely, so it never needs `takes`, and writing `takes` on one, on an ordinary value, on a field, on an element, or on a temporary is an error (`LP010`).

The transfer is a semantic operation. It does not necessarily mean that the underlying object is physically moved in memory.

**Move tracking after `takes`.** After `takes x`, the variable `x` is moved and can no longer be used (`LP001`) until it is reassigned (which is possible only if `x` was declared with `var`, not `let`). Move tracking is conservative across control flow: if `x` is moved on any branch, it counts as moved after the control-flow paths join; similarly, taking a variable declared outside a loop from inside the loop body is rejected (`LP001`) unless the variable is reassigned before the end of the loop body.

**Parameters.** A function that takes ownership of its argument declares the parameter with `takes` before the parameter name, and the caller repeats `takes` at the call site:

```lila
fn process(takes data: single ptr Person) {
    // The function receives the pointer and its associated responsibility.
}

process(takes person)         // person is moved into process and can no longer be used here
```

**Returning a single pointer.** Returning a `single` pointer variable transfers it implicitly:

```lila
fn createData() -> single ptr Data {
    let data: single ptr Data := Data()
    return data               // transfers ownership to the caller
}
```

There is no need to write `return takes data`, although the explicit form is also allowed. A `single` pointer field cannot be returned, because taking a field is `LP010` and copying it is `LP002`.

**`takes` requires an existing variable.** The operand of `takes` must name an existing variable. It cannot be applied to a temporary expression or a function-call result (`LP010`). This keeps ownership transfer explicit and predictable.

**Temporaries.** A temporary, such as a fresh allocation or a function-call result, can be passed directly to a `takes` parameter without writing `takes`. It has no other owner, so there is nothing to make explicit:

```lila
process(Person(age: 30))
process(createPerson())
```

**Fields.** `takes` cannot be applied to a field (`LP010`), because fields cannot be left empty and the language has no null pointer. To move an owned pointer out of an object, the object itself must be transferred. *(Note: `Optional<T>` is now built into the language prelude, while partial moves via `takes` on fields remain disallowed.)*

**Other uses.** `takes` also appears in initialization, assignment and return, and in the conversions of sections 7.3 and 7.4.

## 10. Cleanup and `deinit`

A `struct` or an `object` can declare a `deinit` block. It runs when a value or object of that type is cleaned up, and its purpose is to release whatever the value owns: a file, a handle, or other resources.

```lila
@sideEffects(IO.Console)
object Guard {
    let id: Int
    deinit { println(self.id) }
}
```

**What `deinit` is.**

- It has no parameters, no result type, and no visibility modifier; it cannot be marked `mutating`, `isolated`, or `@pure`, and cannot be called explicitly.
- Inside it, `self` has mutable local access. In an object it can use `self.field` for fields of any visibility, including `isolated` ones, like any method (though it cannot `takes` a field, `LP010`). It cannot be stored, returned, or passed to a persistent or `takes` parameter (section 6.4).
- It is checked against the object's effect bound like every other member.
- It runs before the fields of the value are cleaned up, so every field is still fully initialized while it runs.

**Types with `deinit` are non-copyable.** So is any type that contains one. Copying such a value would duplicate whatever it owns. A non-copyable value can be passed through `local` access modes, or moved by placing it in a `single` pointer and transferring that with `takes`.

**Single ownership only.** A type with `deinit`, a type that contains one, a type with a `single ptr` field, and built-in non-copyable thread handles (`Invocation<R>`, `LiThreadHandle<R>`) can live in an ordinary variable or behind a `single` pointer, but never behind a `multiple` pointer (`LP013`). A `single` pointer to such a type cannot be converted to `multiple` (section 7.3). Built-in types (`String`, `Array`) and `synchronized object` are exempt because their internal storage or synchronization monitor is managed by the runtime and is not a user-visible `single ptr`. Garbage-collected objects have no finalizers. The reasons are given at the end of this section.

**When cleanup runs.**

1. A `single` pointer variable, or a variable holding a value with `deinit`, that still owns its value when its scope ends (including the final `main` scope): at scope exit, including `return`.
2. A moved-from variable: nothing. A conversion with `takes` (section 7.3, 7.4) runs no cleanup either: the object only changes owner.
3. A `takes` parameter: when the callee's scope ends, unless the callee moves it onward.
4. Reassigning a `single` pointer variable: the old object is cleaned at the assignment, **after** the new value is evaluated and **before** the new value is bound.
5. Variables in one scope are cleaned in reverse order of declaration.
6. A value is cleaned by running its own `deinit` first, then cleaning its fields in reverse order of declaration.
7. Temporaries are cleaned at the end of the enclosing statement (unless passed to a `takes` parameter, in which case ownership belongs to the callee under rule 3).

*(Implementation note: Static access checking runs modularly per function after parsing/module resolution and before bytecode lowering and execution on `LilaVM`; no program with a static pointer diagnostic executes. In the current runtime, `multiple ptr` objects use Swift object references without cycle collection, whereas `single ptr` and `deinit` cleanup follow the exact deterministic ordering above.)*

### Why these types cannot be behind `multiple ptr`

Both restrictions come from one fact: `single` and `multiple` objects are cleaned up in different ways. A `single` object is destroyed at a known moment, when its one owner goes away. A `multiple` object is destroyed whenever the garbage collector finds that nobody refers to it, and no one can say when that is.

**`deinit` behind `multiple ptr`.** A `deinit` is code that runs when an object dies, usually to release something, such as closing a file or freeing a handle. With `single` this works well, because it runs when the owner leaves its scope or the object is transferred and its new owner is finished with it. With `multiple` there are several problems:

- It would run at an unpredictable time, maybe on a collector thread, and maybe never if the program exits first. Garbage-collected languages such as C#, Java and Go have finalizers with exactly these properties. They recommend against relying on them, and they added a separate mechanism for deterministic cleanup (`using`, `try`-with-resources, `defer`). In LILA, the deterministic mechanism is the type system itself: a type with cleanup code stays `single`.
- It needs mutable access to the object in order to tear it down, which clashes with the immutability guarantee for objects behind a non-`mut` `multiple ptr`.
- In other languages, a finalizer can store `self` somewhere and bring a dead object back to life. In LILA this cannot happen, because `self` has local access only inside `deinit` (section 6.4). The first two problems remain.

This also matches the `single` to `multiple` conversion rule: an object whose cleanup you would lose control over cannot be frozen and shared.

**`single ptr` fields behind `multiple ptr`.** A `single ptr` field says "this object is the only owner of whatever it points to". Consider:

```lila
struct Connection {
    socket: single mut ptr Socket
}

let c: multiple ptr Connection := ...
```

If such an object is placed behind a `multiple ptr`, many holders can reach the same owner, and this causes three problems:

- **Shared ownership.** `single` means there is exactly one access path to the socket. Behind `multiple ptr`, every holder of `c` can reach it, so the model no longer holds.
- **Cleanup timing.** The socket should be released when its owner dies, but the owner now dies at the collector's discretion. This is the same deterministic-cleanup problem as with `deinit`.
- **Mutation through a frozen object.** With shallow immutability (section 6.2), `c` itself cannot change, but the `Socket` behind its `single mut ptr` field could still be changed by every holder of `c`, at the same time. That is a data race, and a deep immutability check, such as the one used for `std.threads.launch`, would reject it.

**What to do instead.** If something must be shared, make its fields `multiple` too (`multiple ptr` or `multiple mut ptr`). If it owns a resource, keep it `single` and let one owner pass it around with `takes`.

## 11. Function Signatures

Function signatures explicitly describe the kind of access a function requires.

Examples:

```lila
fn inspect(data: multiple ptr Data)

fn modify(data: multiple mut ptr Data)

fn useTemporary(data: local ptr Data)

fn modifyTemporary(data: local mut ptr Data)

fn inspectTemporaryMultiple(data: local multiple ptr Data)

fn consume(takes data: single ptr Data)

fn consumeShort(takes data: ptr Data)       // same as the previous one
```

In a `takes` parameter, `takes` precedes the parameter name (`takes data: single ptr Data`); placing `takes` inside the type annotation (`data: takes single ptr Data`) is a syntax error. A parameter of `single` pointer type without `takes` is an error (`LP012`), because a single pointer cannot be copied. A parameter declared `takes` must be a `single` pointer (`LP012`). At call sites, `mut` is required for mutable pointer arguments and `takes` is required for existing variables passed to `takes` parameters, while temporaries and read-only arguments carry no marker (`LP015`).

The following parameter mode is currently not permitted:

```lila
fn modifyTemporaryMultiple(data: local mut multiple ptr Data)
```

Local pointer modes are currently valid only in function parameter declarations (`LP008` if used in variable, field, or result types).

They should not be interpreted as general-purpose variable types.

The modifier order, and the rule that an omitted kind means `single`, are given in section 3.6. This ordering should be used consistently throughout the language and its documentation.

## 12. Raw Pointers

Raw pointers are a separate concept and are not part of the current pointer model.

They may be introduced later as an explicitly unsafe feature for low-level programming and interoperability. They would be outside the immutability guarantee.

They should not be confused with ordinary LILA pointer categories.

## 13. Current Decisions and Working Architecture

| Subject | Current decision |
|---|---|
| Ordinary variables | Single access by default |
| `single ptr` | General pointer type; one persistent access path, deterministic cleanup |
| `multiple ptr` | General pointer type; multiple persistent access paths, garbage collection |
| Omitted kind | Means `single`; `multiple` is always written |
| `local ptr` | Temporary single-access function parameter mode |
| `local multiple ptr` | Temporary read-only multiple-access function parameter mode; a read-only view, not a guarantee |
| `local multiple mut ptr` / `local mut multiple ptr` | Not currently permitted (`LP006`) |
| Local pointer variables | Declared local variables not supported (`LP008`); inferred local variables derived from `local multiple ptr` parameters allowed; possible future extension |
| Mutable access | Explicitly indicated using `mut`; never implied |
| `let`/`var` vs `mut` | `let`/`var` govern rebinding, `mut` governs the pointee |
| Creating pointers | No `new`; a fresh value assigned to a persistent pointer allocates; allocation is never inferred |
| Immutability guarantee | An object behind a non-`mut` `multiple ptr` is immutable for every pointer; shallow |
| `single` to `multiple` | Allowed with `takes` (freeze); `multiple` to `single` not allowed (`LP009`) |
| `single mut` to `single` (read-only) | Allowed with `takes`; the reverse is not allowed (`LP004`) |
| `multiple mut ptr` to `multiple ptr` | Not allowed (`LP016`); only as a `local` read-only view |
| Persistent multiple mutable access | Permitted |
| Local mutable multiple access | Deferred until additional rules and safeguards are designed |
| Structural mutation | Programmer must currently ensure other access paths remain valid |
| `takes` | Only for `single` pointers; transfers the pointer and its lifetime responsibility; operand is a variable; temporaries may be passed to `takes` parameters without a marker; implicit on return; not on fields (`LP010`) |
| `self` | Local access only inside `fn init` and `deinit` (`LP005` on escape) |
| `deinit` | Allowed on structs and objects; the type becomes non-copyable; runs for single-owned values only; never behind `multiple ptr` (`LP013`) |
| Interior pointers | No persistent pointers to parts of an object |
| Local lifetime | Established by function calls and restricted to their permitted duration |
| Raw pointers | Future unsafe feature, outside the guarantee |

Some details remain open, particularly the exact rules for structural mutation, taking from fields (even with `Optional<T>` now built in, partial moves via `takes` on fields remain disallowed), thawing a read-only `single ptr` into a mutable one, and future safety mechanisms.

The current restriction of local mutable multiple access is intentional. It keeps the initial local access model simpler while leaving room for a more capable version in the future.

### Interactions with Related Features

Subsequent language features build directly on this pointer model without weakening its guarantees:

- **Isolation (`isolated` fields — [ISOLATION_MODEL_AND_RULES.md](ISOLATION_MODEL_AND_RULES.md)):** `isolated` builds on single ownership and non-escaping local access; `isolated` fields cannot contain `multiple ptr` and yield only non-escaping local access outside `self`.
- **Synchronized objects (`synchronized object` — [SYNCHRONIZED_OBJECTS.md](SYNCHRONIZED_OBJECTS.md)):** Because `synchronized object` instances are implicitly heap-shared behind per-instance monitors, wrapping one in any explicit pointer type is rejected (`LP009`), while values of `synchronized object` type are copyable and exempt from `LP013`.
- **Invocations and concurrency (`invocation`, `std.threads.launch` — [INVOCATIONS_AND_LITHREAD_LAUNCH.md](INVOCATIONS_AND_LITHREAD_LAUNCH.md), [OPTIONAL_AND_THREADS.md](OPTIONAL_AND_THREADS.md)):** `invocation` produces `single ptr Invocation<R>`, `std.threads.launch` returns `single ptr LiThreadHandle<R>`, `takes comptime` requires `single ptr Invocation<R>` (`LP012`), both handles are non-copyable (`LP011`) and disallowed behind `multiple ptr` (`LP013`), and `launch` checks deep immutability across fields via compile-time reflection.
- **Closures ([CLOSURES.md](CLOSURES.md)):** Version 1 closures reuse `(P...) -> R`, `single ptr (P...) -> R`, and `local ptr (P...) -> R`, forbid capturing `local` access in escaping closures (`LP005`), and forbid capturing `deinit`-bearing types.
- **Automatic read-only borrows ([READ_ONLY_BORROWS_PLAN.md](READ_ONLY_BORROWS_PLAN.md)):** All function, method, initializer, operator, and closure parameters are immutable bindings (`let` semantics) by default. Non-pointer aggregate/buffer/string/generic value parameters (`String`, `Array`, `Map`, `Set`, `Deque`, `struct`, non-synchronized `object`, `union`, and abstract `T`) are automatically read-only borrowed with zero copying and zero callee drop scans, while enforcing `LP007` when a mutating method receiver overlaps an addressable borrowed argument (e.g., `arr.appendAll(arr)`) or when a mutable global is borrowed across a call carrying `@sideEffects(State)`.
- **Strictness levels ([STRICTNESS_LEVELS.md](STRICTNESS_LEVELS.md)):** `easy`, `moderate`, and `laborious` modes govern whether implicit immediate `newtype` conversions apply during pointer value transfers without relaxing any pointer rules.

### Compiler Diagnostic Codes

The static access checker (`LilaPointerChecker.swift`) reports the following stable diagnostic codes:

| Code | Name | Summary |
|---|---|---|
| `LP001` | use after takes | Use of a moved variable before reassignment |
| `LP002` | cannot copy single access | Copying a `single` pointer, passing a `single` source without `takes`, or copying a `local ptr` |
| `LP003` | write through read-only access | Assignment through a read-only path |
| `LP004` | mutable access from read-only source | Passing a read-only source or temporary as mutable, or adding mutability in a conversion |
| `LP005` | local access escapes | Returning, storing, passing to a persistent/`takes` parameter, or escaping-closure capture of local access (including `self` in `fn init`/`deinit`) |
| `LP006` | local mutable multiple access not permitted | `local multiple mut ptr` / `local mut multiple ptr` in any position |
| `LP007` | conflicting access | Overlapping call arguments where at least one is exclusive (`mut`/`takes`), mutating receiver overlapping a pointer or addressable borrowed argument, borrowing a mutable global into an `@sideEffects(State)` call, or mutating an iterated path inside `for … in` |
| `LP008` | local type not allowed here | Local mode written as a variable, field, or result type |
| `LP009` | conversion not permitted | Any other forbidden conversion (such as `multiple` to `single`, pointer to by-value, or wrapping `synchronized object` in a pointer) |
| `LP010` | takes on unsupported operand | `takes` applied to an ordinary value, `multiple` pointer, field, element, or temporary |
| `LP011` | non-copyable value copied | Copying a value containing `single ptr`, `deinit`, `Invocation`, or `LiThreadHandle` |
| `LP012` | invalid parameter modifier | `single` pointer parameter without `takes`, `takes` on a non-`single` parameter, or `comptime` without `takes` + `single ptr Invocation<R>` |
| `LP013` | resource type behind multiple ptr | Type with `deinit`, `single ptr` field, `Invocation`, or `LiThreadHandle` behind `multiple ptr` |
| `LP014` | pointer from non-fresh value | Initializing, assigning, passing, or returning an existing variable/field/parameter where a persistent pointer requires a fresh value |
| `LP015` | call-site marker mismatch | Missing or extra `mut` / `takes` marker at a call site |
| `LP016` | weakening conversion | Converting a `multiple mut ptr` to a persistent non-`mut` `multiple ptr` |

## 14. Overall Philosophy

LILA's pointer model combines ideas from several established languages.

From C++, it takes inspiration from explicit pointer categories and the distinction between unique and shared access, particularly the concepts represented by `std::unique_ptr` and `std::shared_ptr`.

From Go, Swift and C#, it takes inspiration from the familiar programming model in which multiple references can access and mutate the same object.

LILA does not attempt to reproduce the exact semantics of any of these languages.

Instead, it aims to provide a coherent model in which:

- Ordinary values remain simple.
- Persistent access paths are explicit.
- Single and multiple access have distinct meanings.
- Mutability is independent of access multiplicity, and is never implied.
- An immutable shared object can never acquire a mutable alias.
- Temporary access is provided through function parameters.
- Local multiple access is initially read-only.
- Local mutable multiple access can be considered later with additional safeguards.
- Pointer transfer is explicit through `takes`.
- Cleanup with `deinit` is deterministic, and shared garbage-collected objects have no finalizers.
- Persistent multiple mutable access remains possible, with its risks clearly acknowledged.
- Future safety features can strengthen guarantees without unnecessarily restricting the language.

The guiding principle is to make correct code easier to write and mistakes harder to make, while preserving the flexibility needed for systems programming.
