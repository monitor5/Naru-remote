// swift-tools-version: 5.10
// hs-client: the e2e client for the host setup runtime (docs/handoff/hostsetup-runtime.md).
// Sources/HostSetupCore -> Sources/NaruSession/HostSetup/Core (pure part, its own module here),
// Sources/NaruEngine -> the facade, Sources/NaruCore + Sources/NaruHostTuning -> the model (HostTuning.Flow), Frameworks -> the live engine.
// Unit tests live in the root package (Tests/NaruSessionTests/HostSetup). Run: ./run.sh
import PackageDescription

let package = Package(
    name: "NaruHostSetupTests",
    platforms: [.macOS(.v14)],
    targets: [
        .binaryTarget(name: "FreeRDP", path: "Frameworks/FreeRDP.xcframework"),
        .target(
            name: "NaruEngine",
            dependencies: ["FreeRDP"],
            path: "Sources/NaruEngine",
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
        .target(name: "NaruCore", path: "Sources/NaruCore"),
        .target(name: "NaruHostTuning", dependencies: ["NaruCore"], path: "Sources/NaruHostTuning"),
        .target(name: "HostSetupCore", dependencies: ["NaruCore", "NaruHostTuning"], path: "Sources/HostSetupCore"),
        .executableTarget(name: "hs-client", dependencies: ["NaruEngine", "HostSetupCore", "NaruCore"], path: "Sources/hs-client"),
    ]
)
