# LILA — Isolation Model and Rules

## 1. Purpose

`isolated` establishes an access boundary around an object's internal data.

The fundamental guarantees are:

- **Exactly one object instance has direct field access and persistent ownership of isolated data.**
- **Persistent references to isolated data cannot escape their isolation domain through ordinary safe LILA code.**

The central principle is:

> **Isolation infects everything it touches.**

When code obtains access to isolated data, the compiler tracks that isolation through derived values, pointers, composite data structures, pattern bindings, and calls. Such access cannot escape its isolation domain through ordinary safe LILA code.

The purpose is to make unsafe aliasing and escaping references to internal state impossible in safe code, without requiring programmers to annotate every derived value.

Isolation is fundamentally about **access and provenance**. It determines where data can be accessed from and whether access to that data can escape its original boundary.

### Terminology

- **Isolation domain**: a single object instance together with its `isolated` fields.
- **Owning field**: an `isolated` field. It is the only persistent path through which its data can be reached. Its pointer-bearing data is either constructed by the object itself, or received once from outside as a `single [mut] ptr` via `takes` (or as a freshly constructed composite rvalue — see Section 3).
- **Derived access**: any temporary borrow (`local ptr`, `local mut ptr`, `local multiple ptr`), access path rooted at an `isolated` field, or local value holding such access. Derived access is always isolated, tracked by the compiler, and temporary.
- **Pointer-free type**: a type that cannot contain any pointer (primitives, stateless function references, and composites built solely from pointer-free types — see Section 6).
- **Copyable type**: a type that contains no `single [mut] ptr` and no `struct` or `object` with `deinit` anywhere inside its representation (including inside `__Buffer<T>`, `Array<T>`, `FixedArray<T, N>`, `struct`s, `union`s, `object`s, and `newtype`s).
- **Unisolated value**: a value that carries no derived access to isolated storage. This includes all values of pointer-free types, all valid by-value copies of copyable types (whose isolated fields cannot contain any pointer), and freshly constructed or transferred pointer-bearing values that do not alias any isolated field.

### Why isolation holds (the keystone chain)

In LILA's current pointer model, non-escape of isolated pointers rests primarily on four interlocking rules, with provenance tracking acting as a second line of defense (and preparing for future views/iterators):

1. An `isolated` field's type cannot contain `multiple ptr` anywhere inside it, so only `single ptr` is reachable inside isolated data.
2. A `single ptr` (and any composite, `union`, `Array`, `FixedArray`, or `__Buffer` containing one) is **non-copyable (`LP002`, `LP011`)**, and moving out of an `isolated` field (or out of any field or container reachable through an isolated path) is rejected (`LP010`).
3. Persistent pointers can only wrap fresh allocations (`LP014`), so pointers into an object's interior can only exist as `local` pointer parameters.
4. `local` parameters cannot be returned or stored in fields or globals (`LP005`, `LP008`).

A direct consequence is that **inside isolated data, every pointer-bearing type is non-copyable (`LP011`)**. Because LILA local variable bindings, `match` bindings, `for` loop bindings, and container `.get(i)` calls operate by value (and run deterministic cleanup at scope exit), an isolated `single ptr` can never be copied out into a local variable or temporary; it can only be accessed in place along a path rooted at `self` or borrowed temporarily via a `local` pointer parameter. Any copyable value obtained from an object is therefore guaranteed to contain no pointer into isolated storage.

### Future tripwires

Because the guarantee relies on the chain above, any future language feature that relaxes one of its links must integrate with isolation before landing:

- Persistent pointers to interior storage (taking a persistent pointer to an existing field or variable).
- Moving out of isolated fields or containers — including any future `swap`, `replace`, `take`, or move-out `Array.remove` operation through `local mut ptr` or on an isolated receiver, which would otherwise bypass the restriction on moving out of isolated storage.
- Converting `single ptr` to `multiple ptr`.
- Any future shared pointer kind (such as `single shared ptr`), which must be explicitly banned in `isolated` fields.
- Storable `local` values.
- Closures, views/slices, iterators, and reference/borrow `match` or `for` bindings. *(Note: v1 closures in `Specifications/CLOSURES.md` explicitly disallow capturing `isolated` fields.)*
- Interface / dynamic-dispatch types, whose concrete pointee types cannot be inspected statically — these must be excluded from `isolated` fields unless statically guaranteed to contain no `multiple ptr`.

### Why it is useful

Even without concurrency, isolation lets an object rely on its own invariants. Nobody else holds a persistent pointer into its internal data, so nobody else can mutate or observe that data behind its back. Ordinary `private` does not give this guarantee, because `private` is type-level (other instances of the same type can touch it) and allows `multiple ptr` fields.

Isolation is also the foundation for LILA's concurrency model (`LiThreads` and `synchronized object`s — see `Specifications/SYNCHRONIZED_OBJECTS.md`). Because an object exclusively owns its isolated data tree, it can be moved to another thread without data races. The rules in this document stand on their own without requiring concurrency concepts.

---

## 2. `isolated` as an Object-Field Visibility Modifier

`isolated` is an explicit visibility modifier for fields declared inside `object`s.

It is an alternative to `private` and `public`, not an additional modifier. The three choices are mutually exclusive:

- `isolated`: private to **this specific object instance** (`self` only), plus exclusive ownership of its data and all isolation restrictions in this document.
- `private`: type-level internal visibility (accessible on `self` and on other instances of the same object type), without the isolation restrictions.
- `public`: externally accessible, without the isolation restrictions.

**The default visibility of object fields is `isolated`.**

```lila
object Worker {
    isolated var buffer: single mut ptr Buffer
    private var configuration: multiple ptr Configuration
    public let name: String
}
```

### What an `isolated` field may contain

Everything reachable from an `isolated` field must be exclusively owned by the object. The type of an `isolated` field may consist only of:

- Plain primitive values (`Int*`, `UInt*`, `Float*`, `Bool`, `String`).
- Stateless function references (`(P1, P2) -> R`).
- `struct`s, `union`s, `Array<T>`, `FixedArray<T, N>`, `newtype`s, and nested `object`s built solely from allowed types.
- `single ptr T` and `single mut ptr T`, provided `T` itself satisfies these rules recursively.

*(Note: for `Array<T>` and `FixedArray<T, N>`, because element access `get(i)` / `a[i]` / `remove(at: i)` / `for item in a` currently returns `T` by value, `T` must also be copyable until borrowed element access / views are introduced in Section 15 — see Section 6.)*

A `multiple ptr` or `multiple mut ptr` **anywhere** reachable inside the type of an `isolated` field is a compile-time error, because the pointee could be reached through other pointers. The compiler checks recursively through:

- `single [mut] ptr T` (into `T`),
- `struct` fields,
- `union` variant fields,
- `Array<T>`, `FixedArray<T, N>`, and internal `__Buffer<T>` (into `T`),
- `newtype` underlying types and `alias` targets,
- nested `object` fields (including their `private` and `public` fields, not only their `isolated` fields).

Because this check intentionally looks through encapsulation, standard library collections meant to be usable in `isolated` fields (such as `Array<T>`, `FixedArray<T, N>`, and future `Map<K, V>` / `Set<T>`) must be implemented using `__Buffer<T>` or `single ptr`, not `multiple ptr`.

As a consequence, isolated data always forms an exclusively owned tree rooted at one object instance.

Because `isolated` is the default, omitting the visibility modifier on a field containing `multiple ptr` produces a targeted diagnostic:

```lila
object Node {
    var value: Int                       // default: isolated, valid
    private var next: multiple ptr Node  // must be declared private or public
}
```

Writing `var next: multiple ptr Node` without a modifier produces the error:

> "A `multiple ptr` cannot be isolated. Declare this field `private` or `public`."

### Auto-generated constructors (`init`)

When an object does not declare an explicit `fn init`, LILA's auto-generated `public` constructor continues to work for `isolated` (as well as `private` and `public`) fields, and enforces full pointer and non-copyable ownership transfer on every argument:

- For any field of type `single [mut] ptr T`, the generated constructor parameter automatically requires `takes` (e.g. `Worker(buffer: takes myBuf)`) or a fresh allocation, enforcing exclusive ownership transfer at construction.
- For any field of a **non-copyable composite type** (such as a `struct`, `union`, or nested `object` containing a `single ptr` or `deinit` type), the generated constructor accepts only a **freshly constructed rvalue expression** (e.g. `Worker(pair: Pair(p: Data(1)))`) and rejects existing variables or fields (`LP011`), ensuring the caller cannot retain an alias to any internal `single ptr`.
- As with `private` fields, declaring an explicit `fn init` hides `isolated` fields from external callers when invariants must be controlled internally.

### `operator` declarations (and future static methods) on `object`

In LILA, custom `operator` declarations on an `object` (such as `operator +(a: Self, b: Self) -> Self`) have no `self` receiver and pass their operands **by value** into local parameter bindings:

- **Per-instance restriction:** Because `isolated` fields are strictly per-instance (`self` only), an `operator` body cannot directly access `isolated` fields on its parameters (`a.x`, `b.x`). The same rule applies to any future static methods on `object`s. Attempting to do so produces a targeted diagnostic:
  > "`isolated` field `x` can only be accessed on `self`, not on parameter `a`. Access it through a method or declare `x` as `private`."
- **Non-copyable operands rejected (`LP011`):** Because custom `operator` operands are passed by value, invoking a custom `operator` on a non-copyable operand (such as an `object` or `struct` containing a `single ptr` or `deinit` type) is rejected at compile time (`LP011`).

### Where `isolated` cannot be written

`isolated` cannot be explicitly declared on local variables, function parameters, return types, `struct` fields, `union` variants, global variables, or declarations outside `object`s (and cannot be placed on object methods, `fn init`, `operator`, or associated `type` bindings). The compiler tracks and propagates isolation automatically wherever needed.

---

## 3. The Isolation Boundary

An isolation domain is established by an object's `isolated` fields.

Code inside the object's methods, `init`, and `deinit` can access its own `isolated` fields through `self`. Persistent references to their storage cannot escape the isolation domain through ordinary safe code.

The restriction applies to every kind of pointer or access path, regardless of whether it is read-only or mutable, single or multiple, local or persistent, direct or indirect.

### Exclusive ownership and acquisition

An owning field holds its data exclusively:

- If the object constructs the data itself (e.g. `self.buffer := Buffer()` or `self.pair := Pair(p: Data(1))`), no other path exists.
- If the object receives a pointer from outside and stores it in an `isolated` field, the pointer must be `single [mut] ptr` and must be passed with `takes`. The sender gives up access, establishing exclusivity:

```lila
object Worker {
    isolated var buffer: single mut ptr Buffer

    public fn init(takes buffer: single mut ptr Buffer) {
        self.buffer := takes buffer
    }

    public mutating fn replaceBuffer(takes next: single mut ptr Buffer) {
        self.buffer := takes next
    }
}
```

Derived access is the only other way to reach isolated storage. It is temporary, tracked by the compiler, and cannot escape.

### Objects behind `multiple ptr`

LILA's pointer resource boundary (`LP013`) applies to `object`s as well as `struct`s:

- An `object` containing any `single [mut] ptr` field (whether `isolated`, `private`, or `public`) or a `deinit` struct/object **cannot** be placed behind a `multiple [mut] ptr`.
- An `object` whose fields are all copyable (such as `Counter` below) **may** be placed behind `multiple [mut] ptr` on a single thread; its `isolated` fields remain per-instance and inaccessible from outside. (Thread-sendability rules require `single ptr` or `synchronized object` to share/move mutable state across threads.)

### The boundary is per instance (literal `self` target rule)

An `isolated` field can only be accessed when the **immediate syntactic target** of the member access is the literal keyword `self` (`LilaExpr.selfRef`) inside a method, `init`, or `deinit` of that object. Other instances of the same type cannot touch it directly — not through a parameter `other.field`, and not through a chained path `self.child.field` where `self.child` is another instance of the same type:

```lila
object Counter {
    isolated var counter: Int := 0
    private var next: multiple mut ptr Counter

    public mutating fn merge(other: Counter) {
        self.counter := self.counter + other.counter     // Compile error: target `other` is not `self`
        self.counter := self.counter + self.next.counter // Compile error: target `self.next` is not `self`
    }
}
```

Other instances can still be interacted with through their methods (e.g. `other.getValue()`, `self.next.getValue()`). As a consequence, access to one instance's isolated data can never be mixed with another instance's isolated fields.

### Returning values vs. returning access

Returning a pointer to isolated storage is rejected:

```lila
object Holder {
    isolated var data: single mut ptr Data

    public fn leak() -> single mut ptr Data {
        return self.data // Compile error: cannot copy or move out of isolated field `data`
    }
}
```

Returning a pointer-free value (or any copyable value that contains no pointer to isolated storage) is allowed:

```lila
object Counter {
    isolated var counter: Int := 0

    public fn getValue() -> Int {
        return self.counter // Valid: Int is pointer-free
    }
}
```

### Compiler-generated operations and built-ins

Compiler-generated structural `==` / `!=` and built-in `print` / `println` on an entire `object` run as compiler-controlled, read-only, non-retaining operations: they may inspect field values to compute equality or produce formatted output, and they never copy, expose, or retain any pointer to isolated storage. User-defined `operator ==` / `!=` remain subject to the normal `operator` rules in Section 2.

---

## 4. Where Isolated Access May Live, and What Cannot Escape

### Rule 0: Pointer-free values (and copies of copyable types) are never isolated

A value whose type is **pointer-free** (cannot contain a pointer — see Section 6) never carries isolation provenance, even when read from an `isolated` field. Reading `let n := self.counter` or iterating `for item in self.ints { total := total + item }` produces unisolated values and never taints `n` or `total`.

More generally, because `isolated` fields can never contain `multiple ptr` (Section 2) and any type containing `single ptr` is non-copyable (`LP011`), **no copyable type can hold a pointer into isolated storage**. Any valid by-value copy of a copyable type is therefore unisolated.

### Whitelist for isolated access

For values and access paths that *do* carry isolated access, the rules are defined as a **whitelist**. Isolated access may only exist in:

1. **In-place access paths rooted at `self.<isolatedField>`** (e.g. `self.data.value`, `self.inner.publicPtr.value`) and **direct local bindings (`let` and `var`) or temporaries** inside the method or function that obtained it.
2. **Arguments passed to `local` pointer parameters** (`local ptr`, `local mut ptr`, `local multiple ptr`; see Section 5).
3. **Built-in `print` and `println`**, which are treated as non-retaining read-only uses (equivalent to `local ptr`).

Every other destination is rejected by default.

*(Note: in LILA's current pointer model, because `single ptr` and any composite containing `single ptr` are non-copyable (`LP002`, `LP011`), cannot be moved out of fields (`LP010`), and run deterministic cleanup when a local owning binding exits scope, an isolated `single ptr` or non-copyable composite **cannot** be copied into a local variable, `struct`, `union`, `Array`, `match` binding, or `for` binding. In v1, the only local variable binding that can hold derived isolated access is an inferred `let a := d` alias of a `local multiple ptr` parameter. The general local-composite, `match`, and `for` propagation rules in Section 6 are specified so that when non-owning views, slices, iterators, and reference pattern bindings are introduced in Section 15, they are automatically governed by the same whitelist.)*

### Key consequences

Isolated access cannot be used to:

1. **Return** a pointer or access path to isolated storage from a method.
2. **Escape a pointer to `self`** (see Section 8).
3. **Store in global variables** (even inside `@sideEffects(State)` methods).
4. **Transfer to another thread** (or pass into an `invocation` / `LiThreads.launch`).
5. **Pass to any non-`local` parameter**: this includes `takes param: single [mut] ptr`, `multiple [mut] ptr`, and **by-value** parameters (values of pointer-free / copyable types carry no isolated pointers by Rule 0 and pass by value normally).
6. **Copy or move an isolated `single ptr` (or non-copyable composite) into a local variable, composite constructor (`struct`, `union`, `Array`/`FixedArray`), `newtype`, `match` binding, or `for` binding** (`LP002`, `LP011`, `LP010`): doing so would duplicate an owning `single ptr` and cause deterministic scope cleanup to destroy the isolated field's pointee when the local scope exits.
7. **Write through any pointer dereference** (`p.field := isolated` or `p[i] := isolated` where `p` is a `multiple mut ptr` or `local mut ptr`). Writing through a pointer could leak isolated data to aliases or caller storage even if `p` is a local variable.
8. **Assign to any field**: `public`, `private`, or `isolated` fields — even of `self`. A second persistent path to isolated storage would break exclusive access.
9. **Reference from a nested `fn`** declared inside a method body (nested functions may not capture or read isolated locals or `self`).
10. **Strip isolation via conversions or wrappers**: `newtype` wrapping/unwrapping, `struct`/`union` construction, `match` bindings, `for` loops, custom `operator`s, or other language constructs that create derived values.

### Per-variable tracking for local bindings

Isolation of a direct local binding (`let` or `var`) is **per-variable (flow-insensitive)**: if a mutable local `var c` receives isolated access anywhere in its scope (for example, once future non-owning views exist, via `c := ...` or `c.field := ...`), `c` is treated as isolated for its entire scope and cannot escape anywhere (including on earlier lines inside a loop).

### Assigning new data into `isolated` fields

- **Pointer-free (copyable) values** may be assigned to mutable `isolated` fields normally (e.g. `self.counter := self.counter + 1`, `self.name := newName`).
- **Pointer-bearing (non-copyable) data** may enter an `isolated` field (or a mutable sub-path of an `isolated` field, such as `self.pair.p := ...`) only via **acquisition**: constructing a fresh value locally (including from a call returning freshly owned data) or receiving a `single [mut] ptr` variable via `takes`. Acquired data is newly owned unisolated data, not derived access.

---

## 5. Scoped Use of Isolated Data

Isolation does not prevent ordinary functions from working with isolated data temporarily.

Isolated fields and derived access paths may be passed to any of LILA's three `local` pointer parameter modes:

- `local ptr T` — temporary read-only access.
- `local mut ptr T` — temporary mutable access (requires the `mut` call-site marker and a mutable isolated path, e.g. inside a `mutating fn` or `init`).
- `local multiple ptr T` — temporary read-only aliasable access.

LILA's pointer rules (`LP005`, `LP008`) guarantee that a `local` parameter cannot be returned, stored in fields or globals, converted to a persistent pointer, or passed to `takes`. It may only be used during the call and forwarded to other `local` pointer parameters.

```lila
fn calculate(value: local ptr Int) -> Int {
    return value * 2
}

fn increment(value: local mut ptr Int) {
    value := value + 1
}

object Counter {
    isolated var counter: Int := 0

    public fn doubled() -> Int {
        return calculate(self.counter)
    }

    public mutating fn bump() {
        increment(mut self.counter)
    }
}
```

### Call-site exclusivity for `self` and isolated paths

LILA's single-call exclusivity rule (**Rule A / `LP007`**) applies to `self` and isolated access paths: within a single call, if any argument — or the receiver of a `mutating` method call — is exclusive (`mut` or `takes`), no other argument in the same call may overlap its path:

- `self` overlaps every path rooted at `self` (so `clobber(mut self, mut self.buffer)`, `clobber(mut self, self.buffer)`, and `self.mutatingMethod(self.buffer)` are all rejected).
- `f(buf, takes buf)` is rejected because `buf` and `takes buf` overlap.
- Whenever array subscripts `a[i]` are used as addressable borrow paths (or alongside `mut a`), `a` overlaps `a[i]` and `a[i]` conservatively overlaps `a[j]`.

See Section 14 for the remaining re-entry cases across separate aliases.

---

## 6. Transitive Propagation, Containers, and Copying

### Ownership and non-copyability across composite constructors and bindings

Every composite construction and extraction mechanism in LILA must enforce the pointer ownership and non-copyability rules (`LP002`, `LP010`, `LP011`):

- **`struct`, `union`, `Array`/`FixedArray` literal, and auto-generated `object` construction:** Constructing a composite field or element from a `single [mut] ptr` requires a fresh allocation or `takes <localVar>` (never copying an isolated or non-isolated field `self.p`, which fails `LP002`/`LP010`); constructing a field or element of a non-copyable composite type requires a fresh rvalue expression (`LP011`).
- **`newtype` wrapping and unwrapping:** Wrapping (`Wrap(expr)`) or unwrapping (`Base(expr)`) a `single [mut] ptr` or non-copyable composite from an addressable path/field is rejected (`LP002`, `LP011`) unless transferred from a local `single ptr` variable via `takes` or constructed as a fresh rvalue.
- **`match` statements:** Because `match` evaluates its subject and binds pattern variables (`Some(x) => ...`) **by value** (and cleans up arm bindings on arm exit), matching on a `union` that contains a `single [mut] ptr` or `deinit` type from an addressable path (such as `match self.isolatedUnion`) is rejected as copying a non-copyable value (`LP011`) until borrow/reference pattern bindings exist (Section 15).
- **`Array<T>`, `FixedArray<T, N>`, and `__Buffer<T>`:**
  - `__Buffer<T>` (and therefore `Array<T>` and `FixedArray<T, N>`) is **non-copyable (`LP011`) whenever `T` is non-copyable**.
  - Because `__bufGet<T>` reads existing buffer storage rather than allocating a fresh value, by-value element extraction (`__bufGet<T>`, `Array.get`, `FixedArray.get`, `a[i]`, `Array.remove`, and `for item in a`) is **rejected (`LP002` / `LP011`) whenever `T` is non-copyable** (`single [mut] ptr` or a composite containing one or a `deinit` type). Consequently, `Array<T>` and `FixedArray<T, N>` elements must be copyable until borrowed element access / views are introduced (Section 15).
  - Any future container operation that moves an element out of the container (such as a move-capable `remove`) is a move-out operation and must be rejected when called on an isolated receiver (`self.items`).

### Transitive provenance propagation

Subject to Rule 0 (pointer-free / copyable values carry no isolated pointers), isolation provenance propagates transitively through all access paths, borrows, and future non-owning composites/views:

- Field access (`e.f` is isolated whenever `e` is isolated, regardless of `f`'s visibility modifier)
- `local` pointer borrows (`local ptr`, `local mut ptr`, `local multiple ptr`) and inferred `let` aliases of `local multiple ptr`
- `newtype` wrapping and unwrapping
- Future non-owning views, slices, iterators, and borrow `match` / `for` bindings (Section 15)

### Isolation cannot be removed through assignment

Assigning isolated access to a `private` or `public` field — even on `self` — is rejected. Likewise, writing isolated access through a pointer variable (`p.field := isolated`) is always rejected.

### Pointer-free types, copyable types, and value-copy semantics

- A type is **pointer-free** if it cannot contain any pointer:
  - Primitives (`Int*`, `UInt*`, `Float*`, `Bool`, `String`),
  - Stateless function references (`(P) -> R`),
  - `struct`s, `union`s, `object`s, `Array<T>`, `FixedArray<T, N>`, and `newtype`s composed solely of pointer-free types.
- Values of pointer-free types are never isolated (Rule 0) and may leave the isolation domain freely.
- `String`, `Array<T>`, and `FixedArray<T, N>` must maintain true value-copy semantics (no unsynchronized shared mutable buffer or non-atomic copy-on-write), so copies can safely leave isolation domains and cross threads without hidden sharing.
- An object containing a `single [mut] ptr` (or any non-copyable field, such as a `struct` or `object` with `deinit`) cannot be copied (`LP011`), preserving exclusive ownership.

---

## 7. Isolation Is Contextual, Not Nominal

Isolation does not change the declared type of a value. The type `Person` does not become an "isolated type" simply because one instance is stored in an `isolated` field. The same nominal type can be used in ordinary and isolated contexts.

The compiler tracks isolation purely as a static provenance property during type/pointer checking, with zero runtime representation or overhead.

---

## 8. Nested Objects, Access Paths, and `self`

### Nested objects and transitive path isolation

Isolation follows the **entire access path** rooted at an `isolated` field, even when intermediate or final fields in the path are `public` (or `struct` fields, or `private` fields of the same object type):

```lila
object Department {
    public var lead: single mut ptr Employee
}

object Company {
    isolated var engineering: Department

    public fn inspectLead() {
        // `self.engineering` is isolated, so `self.engineering.lead` is also isolated
        // even though `lead` is declared `public` on `Department`!
        viewEmployee(self.engineering.lead) // Valid if parameter is `local ptr Employee`
    }
}
```

- **Rule for chained paths:** Any member access `e.f` whose base expression `e` is isolated is itself isolated, regardless of whether `f` is a `struct` field or a `public`, `private`, or `isolated` `object` field. It cannot be copied (`LP002`/`LP011`), moved out (`LP010` / Section 15), returned, or passed to a non-`local` parameter.
- **Per-instance privacy at every level:** If a nested object `Person` declares its own `isolated` field `address`, an outer object `Something` holding `isolated var person: Person` cannot access `self.person.address` directly (because the immediate syntactic receiver `self.person` is not `self` — Section 3). `Something` interacts with `self.person` through `Person`'s methods, which pass `self.person` as a `local` receiver (`local ptr Person` for non-mutating methods, `local mut ptr Person` for `mutating` methods).
- **Standing non-leak invariant for object methods:** Inside *any* object method:
  - **Interior pointers to `self`'s fields** (borrowing `self.field` as a `local` pointer) and **`single [mut] ptr`s owned by `self`'s fields** (even if the field is `public` or `private`) can never be returned, copied, moved out, or stored into global variables or out-parameters (`LP002`, `LP005`, `LP010`, `LP014`). This guarantees that a nested object inside an outer object's `isolated` field can never leak a pointer to its internal storage via a method call.
  - **Ordinary `multiple [mut] ptr`s stored in `private` or `public` fields of `self`** (for example, `self.next` in `object Node { private var next: multiple ptr Node }`) are **unisolated** and may be returned or stored normally — because any object type containing a `multiple ptr` field is already excluded from living inside any `isolated` field by Section 2.

### Rules for `self`

LILA `object`s have **value semantics** unless placed behind a pointer (`single ptr` / `multiple ptr`). Inside an object's methods, `self` acts as a `local` receiver (`local ptr Self` in non-mutating methods, `local mut ptr Self` in `mutating` methods):

- **Pointers/references to `self`:** Passing `self` to a `local [mut|multiple] ptr Self` parameter is permitted. A pointer/reference to `self` can **never** be converted to a persistent pointer (`multiple ptr` or `single ptr`), stored in globals or fields, or returned (`LP005`, `LP014`). This guarantees that a nested object inside an `isolated` field can never leak a reference to itself.
- **By-value use of `self`** (e.g. `return self`, `var copy := self`, passing `self` by value):
  - If `Self` is **non-copyable** (contains any `single [mut] ptr` or `deinit` type in any field, or declares `deinit` itself), copying `self` is **rejected** (`LP011` + isolation).
  - If `Self` is **copyable** (`!isNonCopyable(Self)` — meaning none of its fields contain a `single ptr` or `deinit` type, and all of its `isolated` fields are pointer-free), copying `self` produces an **unisolated** copy with its own storage and is **allowed** (even if `Self` also has `private` or `public` `multiple ptr` fields).

---

## 9. Generics

### Generic functions

- Generic functions with `local [mut|multiple] ptr T` parameters accept isolated access just like non-generic functions.
- Generic functions with **by-value** parameters `T` only accept **unisolated** (and copyable, unless a fresh rvalue) values.

*(Passing isolated non-pointer composites to generic functions such as `identity<T>(value: T) -> T` requires `local` for non-pointer parameters and is deferred to Section 15.)*

### Generic objects with `isolated` fields

Generic objects may declare `isolated` fields of type parameter `T` (including by default visibility):

```lila
object Box<T> {
    var value: T   // default: isolated

    public fn get() -> T {
        return self.value
    }
}
```

Because LILA type-checks generic declarations in an abstract pass at declaration time and monomorphizes concrete instantiations from source at compile time, checking works in two explicit passes:

1. **Pass A — Declaration-time abstract check:**
   - Concrete `multiple ptr` types inside `isolated` fields (e.g. `isolated var p: multiple ptr T` or `isolated var xs: Array<multiple ptr Int>`) are rejected immediately.
   - An unconstrained type parameter `T` in `isolated var value: T` is **provisionally treated as copyable and free of `multiple ptr`** during the abstract body check, so methods such as `fn get() -> T { return self.value }` pass declaration-time checking without requiring extra constraint annotations.
2. **Pass B — Monomorphization-time concrete check:**
   - When `Box<Arg>` is instantiated with a concrete type `Arg`, the compiler validates `isolated` fields against `Arg`: instantiating `Box<multiple ptr Data>` is rejected because `multiple ptr` cannot live in an `isolated` field.
   - When monomorphizing methods of `Box<Arg>`, concrete pointer and copyability rules (`LP002`, `LP011`) are enforced on the substituted body: `Box<Int>.get()` succeeds because `Int` is copyable and pointer-free, while `Box<single ptr Data>.get()` is rejected because `single ptr Data` is non-copyable and cannot be copied or moved out of an isolated field.

---

## 10. Function Return Values, Separate Compilation, and Provenance

### Decided from signatures and type summaries

Enforcing isolation across function and method calls never requires inspecting the body of the callee at the call site:

- For **separate compilation**, a compiled module interface only needs each function/method signature plus three type-level summary flags for each nominal type:
  1. `containsMultiplePtr` (for validating `isolated` field declarations in Section 2),
  2. `isNonCopyable` (for `LP011`, `LP013`, and Section 8 `self` copyability), and
  3. `isPointerFree` (for Rule 0).
- **Provenance of call results:**
  1. **Calls whose only isolated inputs are `local` parameters (including `self`):** Because LILA's pointer and ownership rules (`LP002`, `LP005`, `LP008`, `LP010`, `LP011`) guarantee that neither `local [mut|multiple] ptr` arguments nor a `local` method receiver (`self`) can have an internal pointer copied or moved into a return value, the result of such a call is **unisolated**.
     - This allows both free deep-copy helpers and object factory methods to work naturally:
       ```lila
       fn cloneData(src: local ptr Data) -> single mut ptr Data {
           return Data(value: src.value)
       }

       object Worker {
           isolated var buffer: single mut ptr Buffer
           isolated var factory: BufferFactory

           private fn makeBuffer() -> single mut ptr Buffer {
               return Buffer()
           }

           public mutating fn rebuild() {
               self.buffer := self.makeBuffer()      // Valid: freshly owned, unisolated
               self.buffer := self.factory.make()    // Valid: freshly owned, unisolated
           }
       }
       ```
  2. **Future calls that can return derived access** (views, slices, iterators, or lifetime-tied borrows): Once such signatures exist, if an input tied to the return lifetime carries isolated access and the return type can hold a pointer/view, the returned value is **isolated**. If the return type is pointer-free (Rule 0), the result is always **unisolated**.

The same rules apply to custom `operator` invocations.

---

## 11. Errors

In LILA, errors are represented as `union` values (including the built-in `Result<T, E>` union and prefix `try` error propagation). Because `union` construction and `match` enforce `LP002`/`LP011` (Section 6) and pointer-free types are never isolated (Rule 0):

- A `Result` or error `union` cannot copy or move an isolated `single ptr` out of an object, and any future view-bearing error value remains isolated and cannot escape the isolation domain.
- A `Result` or error `union` containing only pointer-free / copyable data (such as error codes, strings, or plain structs) can escape normally.

If LILA adds a dedicated `throws` / error-propagation mechanism in the future, it must enforce the exact same propagation rules.

---

## 12. Construction and Destruction

### Construction (`fn init`)

During `fn init`, the object is only partially constructed. The compiler enforces **compile-time definite initialization** across all control-flow paths in `init`:

- **Per-field definite initialization:** An individual field `self.f` cannot be **read or borrowed (`local [mut|multiple] ptr`)** until `self.f` has been definitely initialized (by a default field initializer or an assignment on every control-flow path reaching that use). An immutable `let` field may be assigned at most once along any path.
- **Whole-object `self` restriction:** Until **every** field of `self` is definitely initialized on all paths reaching the use, `self` as a whole cannot be passed (not even as `local ptr`), copied, returned, or used to call `self.method(...)`.
- Once all fields are definitely initialized, the normal `self` rules from Section 8 apply.
- Pointer-bearing isolated data acquired in `init` (constructed locally as a fresh rvalue or received as `takes param: single [mut] ptr`) follows the exclusive-ownership rules of Section 3.

### Destruction (`deinit`)

- **`struct deinit`:** If a `struct` with `deinit` lives inside an `isolated` field, its `deinit` block may not leak references to its fields into globals or persistent storage.
- **`object deinit`:** For the entire duration of `deinit`, `self` is local-only and cannot be passed out to persistent storage, copied, stored, or returned (`LP005`), and fields cannot be moved out via `takes` (`LP010`).
- **Complete runtime cleanup traversal:** Deterministic cleanup in the runtime must traverse into `struct` fields, `object` fields, `union` active variant fields, and `__Buffer<T>` (`Array` / `FixedArray`) active elements whenever they contain a `single ptr` or `deinit` type.

---

## 13. Unsafe Code and Raw Pointers (Not Yet Designed)

The guarantees in this document apply to ordinary safe LILA code. When raw pointers and foreign (C) function calls are designed, they must follow these constraints:

- Isolated access may be passed to raw pointers or external code only with `local` semantics (the callee cannot retain it).
- Converting a pointer to an integer address is harmless, since an address is not access.
- Converting an integer back to a pointer is unsafe and must never yield safe isolated access.

---

## 14. Known Limitations

**Re-entry through external aliases during a lent `local` pointer.** Single-call overlap with `self` (such as `clobber(mut self, mut self.buffer)` or `self.mutatingMethod(self.buffer)`) is caught statically by Rule A (`LP007`, Section 5). However, if isolated data is lent to a function via `local [mut|multiple] ptr`, and that function reaches the same object through a *separate* path — for example, a mutable global in a `@sideEffects(State)` function, or a second `multiple mut ptr` aliasing a copyable enclosing object passed alongside — and invokes a mutating method that modifies the field, the lent pointer sees the mutation.

Because LILA functions default to `@sideEffects(none)` (preventing global state access) and objects with `single ptr` fields cannot be placed behind `multiple ptr` (`LP013`), this re-entry window is already narrow. Consistent with LILA's pointer model, structural re-entry through separate aliases is not yet prevented and should be kept in mind when building concurrency features on top of isolation.

---

## 15. Deferred Features

The following were intentionally out of scope for the initial version of isolation:

- **Moving out of an `isolated` field (or any path/container rooted at an `isolated` field).** Transferring an owned `single [mut] ptr` out of an `isolated` field with `takes` (or via a move-out container operation) is rejected for now.
- **Closures and callbacks** (and capturing isolated locals from nested `fn`s). *(v1 closures have since been specified separately in `Specifications/CLOSURES.md` and disallow capturing `isolated` fields.)*
- **Iterators** that reference isolated storage.
- **Views, slices, and borrowed element access** (including borrowing non-copyable elements from `Array<T>` / `FixedArray<T, N>` and borrow/reference bindings in `match` and `for`).
- **Passing composite values containing isolated access to functions** (including generic `identity<T>(value: T) -> T` and `wrap<T>(value: T) -> Container<T>`), which requires a form of `local` for non-pointer parameters.
- **`object deinit`** *(subsequently implemented following the Section 12 rules above)*.
- **Interface / dynamic-dispatch types** (Section 1 tripwires).
- **Raw pointers and foreign function calls** (Section 13).
- **Concurrency** (`LiThreads` and `synchronized object`s), which build on top of this isolation model *(see `Specifications/SYNCHRONIZED_OBJECTS.md`)*.

---

## 16. Compiler Implementation Principles

The compiler tracks isolation internally as a provenance property without requiring user annotations on derived values:

- **Expression provenance:** Every expression check returns isolation provenance alongside its lowered AST and resolved type. Values of pointer-free types and valid copies of copyable types always have unisolated provenance (Rule 0).
- **Default visibility:** Object fields default to `isolated` (methods and `operator`s remain `private` by default; `init` remains `public` by default).
- **Exact syntactic `self` check for `isolated` fields:** Reject `target.field` for any `isolated` field unless `target` is `.selfRef` inside the declaring object's method, `init`, or `deinit`.
- **Transitive path isolation:** Propagate isolation across `e.f` whenever `e` is isolated, regardless of `f`'s visibility modifier (`public`, `private`, `isolated`, or `struct` field).
- **Recursive `multiple ptr` & non-copyable validation:**
  - Check `isolated` field types recursively for `multiple ptr` through `single [mut] ptr`, `struct`, `union`, `object` (all visibilities), `Array`, `FixedArray`, `__Buffer`, `newtype`, and `alias` — both at declaration time and on generic monomorphization.
  - Include `.buffer(let elem)` in `isNonCopyable` so `Array<T>` and `FixedArray<T, N>` are non-copyable whenever `T` is non-copyable, and reject `__bufGet<T>` when `T` is non-copyable.
- **Universal pointer-transfer checking (`LP002`, `LP010`, `LP011`):** Run `checkAndLowerPointerValueTransfer` across all value-transfer sites, including `union` variant constructors, `Array`/`FixedArray` literals, auto-generated `object` constructors (with automatic `takes` for `single [mut] ptr` fields and fresh-rvalue requirement for non-copyable composite fields), `newtype` wrap/unwrap, `match` subjects/bindings, `for..in` loops, and custom `operator` operands.
- **Whitelist enforcement:** Reject any destination for isolated access not explicitly permitted by Section 4 (including pointer-dereference writes and nested `fn` captures).
- **Receiver-aware call-site exclusivity (`LP007`):** Include the method receiver (`self`) in Rule A's path-overlap check for `mutating` methods.
- **Flow-insensitive local tainting:** Mark any direct local binding (`let` or `var`) that receives isolated access anywhere in its scope as isolated for its entire scope.
- **Compile-time `init` definite initialization:** Track per-field definite initialization across branches in `init`, rejecting reads/borrows of uninitialized individual fields `self.f` and rejecting whole-object uses of `self` before all fields are initialized.
- **Metadata-only reflection:** Reflection (`reflect.fields(T)`) is strictly compile-time metadata only (never reading, writing, or taking pointers to isolated fields). Add `.isIsolated() -> Bool` to `ReflectFieldInfo` (keeping `.isPublic()` as `false` for both `private` and `isolated`).
- **Clear diagnostics:** Name the originating `isolated` field and object in every error (e.g. *"`self.data` is an `isolated` field of `Holder` and cannot be returned."*).
