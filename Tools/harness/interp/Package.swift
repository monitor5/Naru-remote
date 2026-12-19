// swift-tools-version: 5.10
import PackageDescription
let package = Package(
    name: "interp",
    platforms: [.macOS(.v14)],
    targets: [
        // Sources/interp-harness/Interpolation -> Sources/NaruSession/Render/Interpolation (symlink). Run: ./run.sh
        .executableTarget(name: "interp-harness", path: "Sources/interp-harness"),
    ]
)
