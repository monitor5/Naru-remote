// swift-tools-version: 5.10
// hs-client: the e2e client for the host setup runtime (docs/handoff/hostsetup-runtime.md).
// Sources/HostSetupCore -> Sources/NaruSession/HostSetup/Core (pure part, its own module here),
// Sources/NaruRDP -> the facade, Sources/NaruModel -> the model (HostTuning.Flow), Frameworks -> the live engine.
// Unit tests live in the root package (Tests/NaruSessionTests/HostSetup). Run: ./run.sh
import PackageDescription

let package = Package(
    name: "NaruHostSetupTests",
    platforms: [.macOS(.v14)],
    targets: [
        .binaryTarget(name: "FreeRDP", path: "Frameworks/FreeRDP.xcframework"),
        .target(
            name: "NaruRDP",
            dependencies: ["FreeRDP"],
            path: "Sources/NaruRDP",
            cSettings: [.headerSearchPath("session"), .headerSearchPath("input"), .headerSearchPath("graphics"), .headerSearchPath("clipboard"), .headerSearchPath("channels"), .unsafeFlags(["-Wno-deprecated-declarations", "-fobjc-arc"])],
            linkerSettings: [
                .linkedLibrary("z"), .linkedLibrary("cups"),
                .linkedFramework("Accelerate"), .linkedFramework("AppKit"), .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"), .linkedFramework("Carbon"), .linkedFramework("CoreAudio"),
                .linkedFramework("CoreFoundation"), .linkedFramework("CoreGraphics"), .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"), .linkedFramework("ImageIO"), .linkedFramework("IOKit"),
                .linkedFramework("PCSC"), .linkedFramework("Security"), .linkedFramework("SystemConfiguration"),
                .linkedFramework("UniformTypeIdentifiers"), .linkedFramework("VideoToolbox"),
                .linkedFramework("Metal"), .linkedFramework("IOSurface"),
            ]
        ),
        .target(name: "NaruModel", path: "Sources/NaruModel"),
        .target(name: "HostSetupCore", dependencies: ["NaruModel"], path: "Sources/HostSetupCore"),
        .executableTarget(name: "hs-client", dependencies: ["NaruRDP", "HostSetupCore", "NaruModel"], path: "Sources/hs-client"),
    ]
)
