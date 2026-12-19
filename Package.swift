// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Naru",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Naru", targets: ["Naru"]),
        .executable(name: "naru-probe", targets: ["naru-probe"]),
    ],
    targets: [
        // FreeRDP + WinPR + OpenSSL + json-c as one static archive (scripts/build-freerdp.sh).
        .binaryTarget(name: "FreeRDP", path: "Frameworks/FreeRDP.xcframework"),

        // C / Objective-C facade over FreeRDP.
        .target(
            name: "NaruRDP",
            dependencies: ["FreeRDP"],
            path: "Sources/NaruRDP",
            cSettings: [
                // the facade is grouped by responsibility; its files include each other by name
                .headerSearchPath("session"), .headerSearchPath("input"), .headerSearchPath("graphics"),
                .headerSearchPath("clipboard"), .headerSearchPath("channels"),
                .unsafeFlags(["-Wno-deprecated-declarations", "-fobjc-arc"]),
            ],
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedLibrary("cups"),
                .linkedFramework("Accelerate"),
                .linkedFramework("AppKit"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("ImageIO"),
                .linkedFramework("IOKit"),
                .linkedFramework("PCSC"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("VideoToolbox"),
                // the engine's GPU H.264 post-decode path (patch 0004)
                .linkedFramework("Metal"),
                .linkedFramework("IOSurface"),
            ]
        ),

        // Shared value types + the seam between library UI and sessions.
        .target(name: "NaruModel", path: "Sources/NaruModel"),

        // Session layer: Swift wrapper over NaruRDP, Metal view, input, session windows.
        .target(
            name: "NaruSession",
            dependencies: ["NaruRDP", "NaruModel"],
            path: "Sources/NaruSession"
        ),

        // Connection library: store, Keychain, list / editor UI, .rdp import.
        .target(
            name: "NaruLibraryUI",
            dependencies: ["NaruModel"],
            path: "Sources/NaruLibraryUI"
        ),

        // The app: wires the two layers together.
        .executableTarget(
            name: "Naru",
            dependencies: ["NaruSession", "NaruLibraryUI", "NaruModel"],
            path: "Sources/Naru"
        ),

        // Headless connection tester: connects, saves a PNG of the first frames, exits.
        .executableTarget(
            name: "naru-probe",
            dependencies: ["NaruRDP", "NaruModel"],
            path: "Tools/naru-probe"
        ),

        // Test tool: one headless session driven by commands from a FIFO (real-host checks).
        .executableTarget(
            name: "naru-remote",
            dependencies: ["NaruRDP"],
            path: "Tools/naru-remote"
        ),

        // Unit tests (swift test). Fixtures and golden files are read through #filePath.
        .testTarget(
            name: "NaruModelTests",
            dependencies: ["NaruModel"],
            path: "Tests/NaruModelTests",
            exclude: ["Fixtures", "Golden"]
        ),
    ]
)
