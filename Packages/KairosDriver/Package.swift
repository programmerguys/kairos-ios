// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KairosDriver",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "KairosDriver", targets: ["KairosDriver"])
    ],
    targets: [
        .target(name: "KairosDriver"),
        .testTarget(name: "KairosDriverTests", dependencies: ["KairosDriver"])
    ]
)
