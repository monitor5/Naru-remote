// swift-tools-version: 5.10
// regionbench: catchUp reference vs RectSet micro-benchmark (see Sources/regionbench/main.swift).
// The app's own sources via symlinks, like build/perf/harness.
// Build: swift build -c release -Xswiftc -enable-testing
import PackageDescription
let fw = ["Accelerate", "AppKit", "AudioToolbox", "AVFoundation", "Carbon", "CoreAudio", "CoreFoundation",
          "CoreGraphics", "CoreMedia", "CoreVideo", "ImageIO", "IOKit", "PCSC", "Security", "SystemConfiguration",
          "UniformTypeIdentifiers", "VideoToolbox", "Metal", "IOSurface"]
let package = Package(
    name: "regionbench",
    platforms: [.macOS(.v14)],
    targets: [
        .binaryTarget(name: "FreeRDP", path: "Frameworks/FreeRDP.xcframework"),
        .target(name: "NaruEngine", dependencies: ["FreeRDP"], path: "Sources/NaruEngine",
                cSettings: [.headerSearchPath("session"), .headerSearchPath("input"), .headerSearchPath("graphics"),
                            .headerSearchPath("clipboard"), .headerSearchPath("channels"),
                            .unsafeFlags(["-Wno-deprecated-declarations", "-fobjc-arc"])],
                linkerSettings: ["z", "cups"].map { .linkedLibrary($0) } + fw.map { .linkedFramework($0) }),
        .target(name: "NaruCore", path: "Sources/NaruCore"),
        .target(name: "NaruHostTuning", dependencies: ["NaruCore"], path: "Sources/NaruHostTuning"),
        .target(name: "NaruSession", dependencies: ["NaruEngine", "NaruCore", "NaruHostTuning"], path: "Sources/NaruSession"),
        .executableTarget(name: "regionbench", dependencies: ["NaruSession", "NaruEngine"], path: "Sources/regionbench"),
    ]
)
