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
    dependencies: [
        // Pinned to the 0.15.x line so API drift in later releases cannot break the build.
        .package(url: "https://github.com/pointfreeco/swift-parsing", .upToNextMinor(from: "0.15.2")),
    ],
    targets: [
        .target(
            name: "LilaCompiler",
            dependencies: [
                .product(name: "Parsing", package: "swift-parsing"),
            ]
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
