# Type-Scoped Static Members

Implement `static let` and `static fn` on objects and unions, plus compiler-provided numeric constants (`zero`, `one`, `min`, `max`, `bitWidth`, and floating `infinity`/`nan`).

Clarifications resolved during implementation:

- Access through abstract typespec/union types is not permitted; concrete type-qualified access is used initially.
- Static constants require literal/constant initializer forms and are rejected for mutable state.
- Static functions keep ordinary free-function ownership, effects, generics, first-class function-item, pipe, and call semantics.
- `static` remains contextual and supports only `let` and `fn`.
- Built-in numeric constants use concrete scalar spellings, with float `min = -max`, total storage-bit `bitWidth`, and IEEE comparison behavior.

Follow-up clarifications resolved during completion:

- Static members work on generic owner declarations (`Box<Int>.make(1)`, `Box.make(1)` inference, specialized first-class values, per-instantiation static constants).
- Behavioral `typespec`s may declare `static let` and `static fn` requirements; conformance enforces public static members, signatures, parameter modes, lifetimes, and explicit effect contracts; generic bodies dispatch `T.member`/`T.member(...)` to concrete static members at specialization.
- Numeric constants are available through numeric constrained type parameters (`T.zero`, `T.bitWidth`, `T.max`, etc.) with capability-based member validation (`infinity`/`nan` require a floating-point-guaranteeing bound).
- Static constants lower to shared single-instance globals initialized once at startup (including per concrete generic instantiation); reads are `Pure` and initializer effects are validated once at declaration (pure under a `@effects(Pure)` owner), not charged to read sites.
- Private static members are accessible inside the declaring type (including `Self.member` qualification) and rejected outside it.
