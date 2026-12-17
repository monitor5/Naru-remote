// swift-tools-version: 5.10
// Unit tests for the remote PC optimizer (Sources/NaruModel/HostTuning). Sources/NaruModel is a relative
// symlink to the real sources. Run: cd build/optimizer-tests && swift test
// Regenerate golden files after an intended change: UPDATE_GOLDEN=1 swift test
import PackageDescription
let package = Package(
    name: "NaruOptimizerTests",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "NaruModel", path: "Sources/NaruModel"),
        .testTarget(name: "HostTuningTests", dependencies: ["NaruModel"],
                    exclude: ["Fixtures", "Golden"]),
    ]
)
