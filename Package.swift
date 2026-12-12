// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Shottx", platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Shottx"),
        .testTarget(name: "ShottxTests", dependencies: ["Shottx"]),
    ])
