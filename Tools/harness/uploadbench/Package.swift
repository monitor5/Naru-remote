// swift-tools-version: 5.10
// Upload bench: MetalRenderer.upload (protocol-thread copy into the double-buffered IOSurfaces)
// with synthetic rectangle patterns; checks after every upload that the published buffer equals
// the framebuffer bit for bit. Build: swift build -c release -Xswiftc -enable-testing
// NARU_UPLOAD_SRC=<dir> picks another NaruRender source dir (A/B against a saved copy; the renderer
// lives in NaruRender since the v2 split).
import PackageDescription
import Foundation
let fw = ["Accelerate", "AppKit", "AudioToolbox", "AVFoundation", "Carbon", "CoreAudio", "CoreFoundation",
          "CoreGraphics", "CoreMedia", "CoreVideo", "ImageIO", "IOKit", "PCSC", "Security", "SystemConfiguration",
          "UniformTypeIdentifiers", "VideoToolbox", "Metal", "IOSurface"]
let renderPath = ProcessInfo.processInfo.environment["NARU_UPLOAD_SRC"] ?? "Sources/NaruRender"
let package = Package(
    name: "UploadBench",
    platforms: [.macOS(.v14)],
    targets: [
        .binaryTarget(name: "FreeRDP", path: "Frameworks/FreeRDP.xcframework"),
        .target(name: "NaruEngine", dependencies: ["FreeRDP"], path: "Sources/NaruEngine",
                cSettings: [.headerSearchPath("session"), .headerSearchPath("input"), .headerSearchPath("graphics"), .headerSearchPath("clipboard"), .headerSearchPath("channels"), .unsafeFlags(["-Wno-deprecated-declarations", "-fobjc-arc"])],
                linkerSettings: ["z", "cups"].map { .linkedLibrary($0) } + fw.map { .linkedFramework($0) }),
        .target(name: "NaruCore", path: "Sources/NaruCore"),
        .target(name: "NaruHostTuning", dependencies: ["NaruCore"], path: "Sources/NaruHostTuning"),
        .target(name: "NaruRender", dependencies: ["NaruCore"], path: renderPath),
        .target(name: "NaruSession", dependencies: ["NaruEngine", "NaruCore", "NaruRender", "NaruHostTuning"], path: "Sources/NaruSession"),
        .executableTarget(name: "UploadBench", dependencies: ["NaruSession", "NaruRender", "NaruCore", "NaruEngine"],
                          path: "Sources/UploadBench"),
    ]
)
