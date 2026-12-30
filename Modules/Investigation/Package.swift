// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "InvestigationKit",
    platforms: [.macOS(.v14)],
    products: [.library(name: "InvestigationKit", targets: ["InvestigationKit"])],
    targets: [
        .target(name: "InvestigationKit"),
        .testTarget(name: "InvestigationKitTests", dependencies: ["InvestigationKit"])
    ]
)
