# Static Members Implementation Report — 2026-12-30

Source prompt: [Prompts/STATIC_MEMBERS.md](../Prompts/STATIC_MEMBERS.md).

## Implemented

- Parsed `[public|private] static let` and `static fn` in object and union bodies. `static var`, `isolated static`, mutating/consuming static functions, and duplicate names are rejected by the parser.
- Added static metadata to object methods, preserved it through module rewriting and source-cache DTOs, and separated static members from instance lookup tables.
- Registered static functions as synthetic receiverless functions so ordinary call inference, effects, generics, forward pipe, and first-class function-item lowering apply. Static functions lower as ordinary top-level IR functions and have no runtime dispatch.
- Added static constant lookup for literal/operator trees, union constructors, object constructors, and values composed from these forms.
- Added concrete numeric constants for `Int8..Int64`, `Int`, `UInt8..UInt64`, `Float32`, `Float64`, and `Float`.
- Added `LoweredObjectMethod.isStatic` and static function registration in the IR lowerer.
- Invalidated compilation caches by bumping the schema version.

## Follow-up completion

All gaps recorded in the first-half report and `docs/CODE_HEALTH.md` are now resolved:

- **Generic owner static members:** Generic objects/unions split static members out of instance method lowering, preserve/substitute `staticMethods` across monomorphization, cache DTOs, and projected types, and support explicit or inferred owner type arguments, generic static function calls, first-class specialized static function values, and per-instantiation static constants. Static functions on generic owners prebind explicit owner type params while inferring standalone generic parameters. `Self.member` resolves through the owning type and private access is enforced (`requireStaticMemberAccess`).
- **Behavioral-typespec static requirements:** Added `static fn` / `static let` requirement syntax parsing, AST/cache DTO support, resolution, validation, capability extraction (`TypeCapabilities.staticMembers`), flattening, and conformance verification (public visibility, kind matching, parameter modifiers/count, return covariance, lifetime, explicit effect contracts, static/free-function effect semantics). Added abstract resolution and specialization rewriting for `T.member`/`T.member(...)`, including typespec label sanitization bypasses and `Self`/associated-type substitution.
- **Constrained numeric constants:** Capability-based validation in `abstractNumericConstant` covers `Number`, `Integer`, `SignedInt`, `UnsignedInt`, `FloatingPoint`, aliases, and composed constraints (`infinity`/`nan` only when floating-point-guaranteed); `TypeSubstitutionRewriter` folds abstract numeric constants and `__lilaNumericConstant` intrinsics during specialization, with matching checker support and clean `undefinedMember` diagnostics for invalid members.
- **Shared static constant storage:** Static constants lower to shared globals initialized once at program startup (per concrete generic instantiation) rather than being re-evaluated or inlined at each read site. `LoweredASTBuilder` seeds canonical static-constant variable types for top-level and instantiated owners; IR lowering registers immutable globals with init functions; cache DTOs preserve static flags. Initializers are checked once at declaration (under `@effects(Pure)` when the owner is pure), while reads are pure. Fixed canonical owner naming (`name` rather than synthetic `callGraphID`) for local/nested owners, and removed leftover debug output.

## Tests and documentation

- `Tests/LilaStaticMembersTests.swift` now covers qualified calls/constants, composite constants, first-class values, pipe calls, generic static inference, union statics, numeric constants, rejected instance access/initializer forms, generic owner statics (functions, constants, first-class values, unions, constrained constants), constrained numeric constants and invalid members, behavioral-typespec static requirements (conformance, generic dispatch, labels, effects, parser rejections), shared constant storage/effect validation, and private/`Self` qualification.
- Documented behavior in `docs/LANGUAGE_REFERENCE.md`, `docs/language/STATIC_MEMBERS.md`, `docs/language/TYPESPECS_AND_GENERICS.md`, and `docs/language/SIDE_EFFECTS.md`.
