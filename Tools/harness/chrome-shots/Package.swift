// swift-tools-version: 5.10
import PackageDescription
let package = Package(
    name: "ChromeHarness",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "Chrome", path: "Sources/Chrome"),
        .executableTarget(name: "ChromeHarness", dependencies: ["Chrome"], path: "Sources/ChromeHarness"),
        .testTarget(name: "ChromeTests", dependencies: ["Chrome"], path: "Tests/ChromeTests"),
    ]
)
