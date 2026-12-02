// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftACP",
    platforms: [.macOS(.v13)],
    products: [.library(name: "ACP", type: .dynamic, targets: ["ACP"])],
    targets: [
        .target(name: "ACP"),
        .testTarget(name: "ACPTests", dependencies: ["ACP"]),
    ]
)
