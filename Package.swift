// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AirmaiDXiOSRuntime",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "AirmaiDXRuntimeCore", targets: ["AirmaiDXRuntimeCore"])],
    targets: [
        .target(name: "AirmaiDXRuntimeCore", path: "Sources/Core"),
        .testTarget(name: "AirmaiDXRuntimeCoreTests", dependencies: ["AirmaiDXRuntimeCore"], path: "Tests/CoreTests")
    ],
    swiftLanguageModes: [.v5]
)

