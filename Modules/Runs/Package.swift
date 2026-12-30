// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RunKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "RunKit", targets: ["RunKit"]),
        .executable(name: "highwater", targets: ["highwater"])
    ],
    targets: [
        .target(name: "RunBridge"),
        .target(name: "RunKit", dependencies: ["RunBridge"]),
        .executableTarget(name: "highwater", dependencies: ["RunKit"]),
        .testTarget(name: "RunKitTests", dependencies: ["RunKit", "highwater"])
    ]
)
