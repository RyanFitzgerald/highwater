// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HighwaterCore",
    platforms: [.macOS(.v14)],
    products: [.library(name: "HighwaterCore", targets: ["HighwaterCore"])],
    targets: [
        .target(name: "HighwaterCore"),
        .testTarget(name: "HighwaterCoreTests", dependencies: ["HighwaterCore"])
    ]
)
