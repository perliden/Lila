# Type-Scoped Static Members (`static let` / `static fn`)

`object`, `local object`, `isolated object`, `synchronized object`, and `union` declarations may contain type-scoped constants and receiverless functions. They are accessed through the type, not through an instance.

```lila
object Port {
    public let value: UInt16
    public static let maxPort: UInt16 := 65535
    public static let http: Port := Port(80)

    public static fn parse(n: UInt16) -> Port {
        return Port(n)
    }
}

fn main() {
    let p := Port.parse(80)       // type-qualified call
    let f := Port.parse           // first-class function value
    println(80 |> Port.parse())   // ordinary callable, so forward pipe works
    println(Port.maxPort)
}
```

## Visibility and naming

- `static let` and `static fn` accept `public` or `private`; the default is `private`. `isolated static` is rejected.
- On isolated and synchronized objects the normal ban on private instance members does not apply to static members: they have no receiver and do not cross an instance-isolation boundary.
- A static name shares the type's namespace and cannot duplicate an instance field, method, operator, variant, or another static member.
- `p.parse` and bare `parse` inside the declaring type do not find static members. Write `Port.parse` or `Self.parse`.
- A union constant such as `Color.defaultColor` is a value expression, not a variant pattern.

## Static constants

`static let name: Type := expr` requires an explicit type and initializer. The accepted initializer forms are literals, constant operator trees, constructors, and union values composed from those forms. `static let` does **not** require `Frozen`; it requires only the existing compile-time literal/constructor/variant initializer forms. Static constants may be read in runtime expressions and compile-time contexts (`Pure` reads).

A containsSync union may declare non-sync literal/variant constants (for example `union MetricsSink = | Disabled | Enabled(sync mut ptr Metrics)` with `static let fallback: MetricsSink := MetricsSink.Disabled`). A live sync handle cannot be created in a static/comptime initializer, so constants that store an actual sync handle are impossible; reads of non-sync variants remain `Pure` and never store a live handle. `comptime` expressions may likewise construct/pass/match/copy/drop non-sync variants of containsSync unions, while constructing/matching sync variants or synchronized objects remains rejected.

Static constants are stored in a single shared instance per declaring type (or per concrete generic instantiation). The initializer runs once during program startup rather than being re-evaluated at each read site, so constructor effects are validated once at declaration and reads remain pure:

```lila
object Shared {
    public let v: Int
    public fn init(v: Int) {
        println("init once")
        self.v := v
    }
    public static let instance: Shared := Shared(42)
}

@effects(Pure)
fn value() -> Int {
    return Shared.instance.v   // pure read; constructor effect is not charged here
}
```

## Static functions

A `static fn` has no `self` and cannot be `mutating` or `take fn`. Its parameters and return type otherwise follow ordinary free-function ownership and effects rules: Copyable containsSync `Self` parameters pass by value copy, `!Copyable` containsSync `Self` parameters require `take`, and static functions cannot be `take fn` or `mutating`. It may declare standalone generic parameters:

```lila
object Util {
    public static fn id<T>(x: T) -> T = x
}
```

Generic parameters are inferred at call sites (`Util.id(42)`). Explicit enclosing type arguments are not required for non-generic owners.

## Generic owner types

Static members are also supported on generic objects and unions. Each concrete instantiation owns its static constants, while generic static functions participate in ordinary generic specialization:

```lila
object Box<T> {
    public let value: T
    public static let tag: Int := 7
    public static fn make(x: T) -> Box<T> { return Box<T>(x) }
    public static fn id<U>(x: U) -> U { return x }
}

fn main() {
    let a := Box.make(11)          // owner type argument inferred
    let b := Box<Int>.make(12)     // explicit owner type arguments
    let f := Box<Int>.make         // specialized first-class value
    println(Box<Int>.tag)          // shared per-instance static constant
    println(Box<Int>.id("ok"))     // standalone generic parameter inferred
}
```

## Behavioral typespec static requirements

A behavioral `typespec` body may declare `static let` constants and `static fn` functions. Conforming objects and unions must provide matching `public` static members; static functions keep ordinary free-function effects, ownership, and `@effects(...)` contract rules:

```lila
typespec Factory<T> = object {
    static fn make(value: T) -> Self
    static let tag: Int
    fn get() -> T
}

object Box<U> implements Factory<U> {
    public let value: U
    public static let tag: Int := 5
    public static fn make(n: U) -> Box<U> { return Box<U>(n) }
    public fn get() -> U { return self.value }
}

fn build<V, F: Factory<V>>(v: V) -> F {
    return F.make(value: v)
}

fn tagOf<F: Factory<Int>>() -> Int { return F.tag }
```

Static requirement dispatch is checked parametrically at declaration time and resolved to the concrete owner's static member during monomorphization. Intersections combine static capabilities and unions retain only static members guaranteed by both branches.

Static `fn` requirements may declare method type/`comptime` parameters (Tier 2):

```lila
typespec Factory = object {
    static fn build<T: Formattable>(value: T) -> Self
}

object Box implements Factory {
    public let v: String
    public fn init(v: String) { self.v := v }
    public static fn build<U: Formattable>(value: U) -> Box = Box(v: "ok")
}

fn makeExplicit<F: Factory>(x: String) -> F = F.build<String>(x)
fn makeInferred<F: Factory>(x: String) -> F = F.build(x)
```

Conforming static methods must match the requirement's generic parameter count/order/kinds, `<local?>` polarity, canonical bounds, parameter/ownership modes, return type, `@lifetime`, and explicit effect contract (exact alpha-equivalent conformance). Constrained calls support explicit, inferred, and partial leading method type arguments, and resolve to the concrete static function specialization with zero runtime dispatch. Generic static requirement dispatch via `T.build<...>(...)` is supported; first-class/invocation targets for generic static methods remain subject to the Tier 1 limits.

## Constrained-type numeric constants

Numeric constants are available through constrained type parameters as well as concrete type names. A numeric constraint (`Number`, `Integer`, `SignedInt`, `UnsignedInt`, `FloatingPoint`, or a typespec alias/composition implying them) exposes `zero`, `one`, `min`, `max`, and `bitWidth`; floating-point constraints additionally expose `infinity` and `nan`:

```lila
fn zero<T: Number>() -> T { return T.zero }
fn bits<T: Number>() -> Int { return T.bitWidth }
fn inf<T: FloatingPoint>() -> T { return T.infinity }

fn main() {
    println(zero<Int>())   // 0
    println(bits<Int8>())  // 8
    println(inf<Float>())  // inf
}
```

`T.infinity` and `T.nan` are rejected when the constraint does not guarantee `FloatingPoint` (for example `T: Number`); unconstrained type parameters cannot access numeric constants. The constants are lowered to concrete literals when the type parameter is specialized.

## Built-in numeric constants

Concrete numeric types expose:

| Members | Types |
| :--- | :--- |
| `zero`, `one`, `min`, `max`, `bitWidth` | all numeric scalar types |
| `infinity`, `nan` | `Float32`, `Float64`, and their alias `Float` |

`bitWidth` measures storage bits. Floating `min` is `-max` (the most negative finite value), not the smallest positive normal value. NaN has no stable payload promise; it compares unequal to itself even when written as a constant.

## Current limits

Type constants have no mutable form (`static var` is rejected), and structs/newtypes do not support static members.
