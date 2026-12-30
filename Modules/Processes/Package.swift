// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ProcessKit",
    platforms: [.macOS(.v14)],
    products: [.library(name: "ProcessKit", targets: ["ProcessKit"])],
    targets: [
        .target(name: "DarwinBridge"),
        .target(name: "ProcessKit", dependencies: ["DarwinBridge"]),
        .testTarget(name: "ProcessKitTests", dependencies: ["ProcessKit"],
                    resources: [.copy("Fixtures")])
    ]
)
