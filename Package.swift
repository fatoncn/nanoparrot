// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "NanoParrot",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "NanoParrotCore"),
        .testTarget(name: "NanoParrotTests", dependencies: ["NanoParrotCore"])
    ]
)
