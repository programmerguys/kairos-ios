// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KairosBrain",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "KairosBrain", targets: ["KairosBrain"]),
    ],
    targets: [
        .target(
            name: "KairosBrain",
            path: "Sources/KairosBrain"
        ),
        .testTarget(
            name: "KairosBrainTests",
            dependencies: ["KairosBrain"],
            path: "Tests/KairosBrainTests"
        ),
    ]
)
