// swift-tools-version: 5.10
// Test package for Naru's multi-monitor module. In the scratch copy the sources are symlinks to
// Sources/NaruSession/MultiMonitor/*.swift and Sources/NaruModel; build/multimon-tests holds copies.
import PackageDescription
let package = Package(
    name: "NaruMultiMon",
    platforms: [.macOS(.v14)],
    products: [.library(name: "NaruMultiMon", targets: ["NaruMultiMon"])],
    targets: [
        .target(name: "NaruModel", path: "Sources/NaruModel"),
        .target(name: "NaruMultiMon", dependencies: ["NaruModel"]),
        .testTarget(name: "NaruMultiMonTests", dependencies: ["NaruMultiMon", "NaruModel"]),
    ]
)
