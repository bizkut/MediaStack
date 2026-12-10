// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MediaStack",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "MediaStackCore", targets: ["MediaStackCore"]),
        .executable(name: "mediastackctl", targets: ["mediastackctl"]),
        .executable(name: "MediaStack", targets: ["MediaStack"]),
    ],
    targets: [
        .target(name: "MediaStackCore"),
        .executableTarget(name: "mediastackctl", dependencies: ["MediaStackCore"]),
        .executableTarget(name: "MediaStack", dependencies: ["MediaStackCore"]),
        .testTarget(name: "MediaStackCoreTests", dependencies: ["MediaStackCore"]),
    ]
)
