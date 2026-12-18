// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KairosSpeech",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "KairosSpeech", targets: ["KairosSpeech"]),
    ],
    targets: [
        .target(
            name: "KairosSpeech",
            path: "Sources/KairosSpeech"
        ),
        .testTarget(
            name: "KairosSpeechTests",
            dependencies: ["KairosSpeech"],
            path: "Tests/KairosSpeechTests"
        ),
    ]
)
