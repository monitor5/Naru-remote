// swift-tools-version: 5.10
// Render harness: drives the real session window (SessionWindowController + MetalDesktopView +
// MetalRenderer + FrameInterpolator, the app's own sources via symlinks) against a local test
// server and measures presentation. Build: swift build -c release -Xswiftc -enable-testing
import PackageDescription
let fw = ["Accelerate", "AppKit", "AudioToolbox", "AVFoundation", "Carbon", "CoreAudio", "CoreFoundation",
          "CoreGraphics", "CoreMedia", "CoreVideo", "ImageIO", "IOKit", "PCSC", "Security", "SystemConfiguration",
          "UniformTypeIdentifiers", "VideoToolbox", "Metal", "IOSurface"]
let package = Package(
    name: "RenderHarness",
    platforms: [.macOS(.v14)],
    targets: [
        .binaryTarget(name: "FreeRDP", path: "Frameworks/FreeRDP.xcframework"),
        .target(name: "NaruRDP", dependencies: ["FreeRDP"], path: "Sources/NaruRDP",
                cSettings: [.headerSearchPath("session"), .headerSearchPath("input"), .headerSearchPath("graphics"), .headerSearchPath("clipboard"), .headerSearchPath("channels"), .unsafeFlags(["-Wno-deprecated-declarations", "-fobjc-arc"])],
                linkerSettings: ["z", "cups"].map { .linkedLibrary($0) } + fw.map { .linkedFramework($0) }),
        .target(name: "NaruModel", path: "Sources/NaruModel"),
        .target(name: "NaruSession", dependencies: ["NaruRDP", "NaruModel"], path: "Sources/NaruSession"),
        .executableTarget(name: "RenderHarness", dependencies: ["NaruSession", "NaruModel", "NaruRDP"],
                          path: "Sources/RenderHarness"),
    ]
)
