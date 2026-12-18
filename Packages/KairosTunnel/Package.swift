// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KairosTunnel",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "KairosTunnel", targets: ["KairosTunnel"])
    ],
    targets: [
        .target(name: "KairosTunnel"),
        .testTarget(name: "KairosTunnelTests", dependencies: ["KairosTunnel"])
    ]
)
