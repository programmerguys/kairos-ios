// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KairosLoop",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "KairosLoop", targets: ["KairosLoop"]),
    ],
    dependencies: [
        .package(path: "../KairosBrain"),
    ],
    targets: [
        .target(
            name: "KairosLoop",
            dependencies: ["KairosBrain"],
            path: "Sources/KairosLoop"
        ),
        .testTarget(
            name: "KairosLoopTests",
            dependencies: ["KairosLoop", "KairosBrain"],
            path: "Tests/KairosLoopTests"
        ),
    ]
)
