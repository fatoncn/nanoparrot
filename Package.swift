// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "NanoParrot",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "NanoParrotCore"),
        .executableTarget(name: "NanoParrot", dependencies: ["NanoParrotCore"]),
        .testTarget(name: "NanoParrotTests", dependencies: ["NanoParrot", "NanoParrotCore"])
    ]
)
