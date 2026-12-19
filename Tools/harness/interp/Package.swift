// swift-tools-version: 5.10
import PackageDescription
let package = Package(
    name: "interp",
    platforms: [.macOS(.v14)],
    targets: [
        // Interpolation/ is copied verbatim into Naru's Sources/NaruSession/Interpolation.
        .executableTarget(name: "interp-harness", path: "Sources/interp-harness"),
    ]
)
