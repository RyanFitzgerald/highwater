// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PlatformKit",
    platforms: [.macOS(.v14)],
    products: [.library(name: "PlatformKit", targets: ["PlatformKit"])],
    targets: [
        .target(name: "PlatformBridge"),
        .target(name: "PlatformKit", dependencies: ["PlatformBridge"]),
        .testTarget(name: "PlatformKitTests", dependencies: ["PlatformKit"])
    ]
)
