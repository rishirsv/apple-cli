// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "apple-cli",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "apple-cli", targets: ["apple-cli"])],
    targets: [
        .target(name: "AppleCore"),
        .executableTarget(name: "apple-cli", dependencies: ["AppleCore"]),
        .testTarget(name: "AppleCoreTests", dependencies: ["AppleCore"])
    ]
)
