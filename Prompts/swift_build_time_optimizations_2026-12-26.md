# Swift Build-Time Investigation & Optimizations (2026-12-26)

## User Requests

1. > Please investigate if anything can be done to reduce the 131s build time for swift sources and write a report about it.
2. > Ok, go ahead and implement the 3 low risk changes, and measure build times after that!

## Clarifications / Outcomes During Implementation

- `swift-parsing` removal and the `LilaCacheDTOs.swift` split (8 domain files under `Sources/LilaCompiler/LilaCacheDTOs/`) were implemented and verified with 0 warnings and all 1,012 debug tests passing.
- The 3rd change (`-use-ld=lld` on Linux via `linkerSettings` in `Package.swift`) built cleanly with 0 warnings in 54.34 s (53.40 s SwiftPM) but caused an immediate runtime `SIGSEGV` (`Bad pointer dereference at 0x0000000000000010` in `StatementList.parse(_:)`) in both `lila` and `LilaCompilerTests.so` under Swift 6.4.4 `swiftbuild` on Linux. Bisecting against `-use-ld=gold` confirmed `ld.lld` was the sole cause, so `ld.lld` was reverted in favor of Swift's default Linux `ld.gold` linker.
