// swift-tools-version: 6.0
// Package version: 0.0.2 (SwiftPM versions packages via git tags; see tag v0.0.2)
import PackageDescription

let package = Package(
    name: "LilaCompiler",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "LilaCompiler", targets: ["LilaCompiler"]),
        .executable(name: "lila", targets: ["LilaCLI"]),
    ],
    targets: [
        .target(
            name: "LilaCompiler"
        ),
        .executableTarget(
            name: "LilaCLI",
            dependencies: ["LilaCompiler"]
        ),
        .executableTarget(
            name: "LilaBench",
            dependencies: ["LilaCompiler"]
        ),
        .testTarget(
            name: "LilaCompilerTests",
            dependencies: ["LilaCompiler"]
        ),
    ]
)
