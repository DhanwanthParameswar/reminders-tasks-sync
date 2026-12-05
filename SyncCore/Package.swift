// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "SyncCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "SyncCore", targets: ["SyncCore"]),
    ],
    targets: [
        .target(name: "SyncCore"),
        .testTarget(name: "SyncCoreTests", dependencies: ["SyncCore"]),
    ]
)
