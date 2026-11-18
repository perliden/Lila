// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LilaCompiler",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "LilaCompiler", targets: ["LilaCompiler"]),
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
        .testTarget(
            name: "LilaCompilerTests",
            dependencies: ["LilaCompiler"]
        ),
    ]
)
