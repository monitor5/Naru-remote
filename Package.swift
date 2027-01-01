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
            name: "NaruEngine",
            dependencies: ["FreeRDP"],
            path: "Sources/NaruEngine",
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

        // Shared value types + the seam between library UI and sessions (Foundation only).
        .target(name: "NaruCore", path: "Sources/NaruCore"),

        // Remote PC optimizer: catalog, recommendation, scripts, the check/apply/undo flow.
        .target(name: "NaruHostTuning", dependencies: ["NaruCore"], path: "Sources/NaruHostTuning"),

        // Renderer: Metal desktop textures, upload / draw / present pacing, frame interpolation,
        // region math. Metal / CoreVideo / VideoToolbox + NaruCore only: no engine, no windows.
        .target(name: "NaruRender", dependencies: ["NaruCore"], path: "Sources/NaruRender"),

        // Session layer: Swift wrapper over NaruEngine, Metal view, input, session windows.
        .target(
            name: "NaruSession",
            dependencies: ["NaruEngine", "NaruCore", "NaruRender", "NaruHostTuning"],
            path: "Sources/NaruSession"
        ),

        // Connection library: store, Keychain, list / editor UI, .rdp import.
        .target(
            name: "NaruLibraryUI",
            dependencies: ["NaruCore", "NaruHostTuning"],
            path: "Sources/NaruLibraryUI"
        ),

        // The app: wires the two layers together.
        .executableTarget(
            name: "Naru",
            dependencies: ["NaruSession", "NaruLibraryUI", "NaruCore"],
            path: "Sources/Naru"
        ),

        // Headless connection tester: connects, saves a PNG of the first frames, exits.
        .executableTarget(
            name: "naru-probe",
            dependencies: ["NaruEngine", "NaruCore"],
            path: "Tools/naru-probe"
        ),

        // Test tool: one headless session driven by commands from a FIFO (real-host checks).
        .executableTarget(
            name: "naru-remote",
            dependencies: ["NaruEngine"],
            path: "Tools/naru-remote"
        ),

        // ---- Tests (swift test; scripts/test.sh runs these plus the loopback suites) ----
        // Fixtures and golden files are read through #filePath.
        .testTarget(
            name: "NaruCoreTests",
            dependencies: ["NaruCore"],
            path: "Tests/NaruCoreTests"
        ),
        .testTarget(
            name: "NaruHostTuningTests",
            dependencies: ["NaruHostTuning", "NaruCore"],
            path: "Tests/NaruHostTuningTests",
            exclude: ["Fixtures", "Golden"]
        ),
        // Pure logic of the session layer: multi-monitor geometry/plan, chrome, host setup, keyboard,
        // render layout checks. Host-setup tests reuse the optimizer's SimHost from NaruHostTuningTests.
        .testTarget(
            name: "NaruSessionTests",
            dependencies: ["NaruSession", "NaruCore", "NaruHostTuning", "NaruHostTuningTests"],
            path: "Tests/NaruSessionTests"
        ),
        // Library logic: .rdp / rdp:// import and the confirmation before connecting.
        .testTarget(
            name: "NaruLibraryUITests",
            dependencies: ["NaruLibraryUI", "NaruCore"],
            path: "Tests/NaruLibraryUITests"
        ),
        // Renderer logic without the engine (no FreeRDP link): region math (RectSet, catchUp,
        // painted coverage) and the interpolation schedule.
        .testTarget(
            name: "NaruRenderTests",
            dependencies: ["NaruRender", "NaruCore"],
            path: "Tests/NaruRenderTests"
        ),
        // C/ObjC unit tests of the facade (input ring, clipboard converters, monitor validation).
        // The cases are plain C in their own target (they need the facade's internal headers);
        // NaruEngineTests runs each one as an XCTest.
        .target(
            name: "NaruEngineTestCases",
            dependencies: ["NaruEngine"],
            path: "Tests/NaruEngineTestCases",
            cSettings: [
                .headerSearchPath("../../Sources/NaruEngine/session"), .headerSearchPath("../../Sources/NaruEngine/input"),
                .headerSearchPath("../../Sources/NaruEngine/clipboard"), .headerSearchPath("../../Sources/NaruEngine/graphics"),
                .unsafeFlags(["-fobjc-arc", "-Wno-deprecated-declarations"]),
            ]
        ),
        .testTarget(
            name: "NaruEngineTests",
            dependencies: ["NaruEngineTestCases"],
            path: "Tests/NaruEngineTests"
        ),
    ]
)
