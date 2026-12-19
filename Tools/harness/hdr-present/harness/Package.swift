// swift-tools-version: 5.10
// HDR presentation test (hdr.md §3.3): synthetic 10-bit PQ / HLG / wide-gamut HEVC streams decoded by
// the real engine (freerdp_hevc_*), the facade's colour hook (naru_colour_surface_command) producing the
// HDR plane, and the real MetalRenderer + MetalDesktopView presenting it into hidden windows; drawables
// read back and compared with colourtest's independent float64 reference.
import Foundation
import PackageDescription
let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let fw = ["Accelerate","AppKit","AudioToolbox","AVFoundation","Carbon","CoreAudio","CoreFoundation","CoreGraphics","CoreMedia","CoreVideo","ImageIO","IOKit","PCSC","Security","SystemConfiguration","UniformTypeIdentifiers","VideoToolbox","Metal","IOSurface"]
let package = Package(
    name: "HDRPresent",
    platforms: [.macOS(.v14)],
    targets: [
        .binaryTarget(name: "FreeRDP", path: "Frameworks/FreeRDP.xcframework"),
        .target(name: "NaruEngine", dependencies: ["FreeRDP"], path: "Sources/NaruEngine",
                cSettings: [.headerSearchPath("session"), .headerSearchPath("input"), .headerSearchPath("graphics"), .headerSearchPath("clipboard"), .headerSearchPath("channels"), .unsafeFlags(["-Wno-deprecated-declarations", "-fobjc-arc"])],
                linkerSettings: ["z","cups"].map { .linkedLibrary($0) } + fw.map { .linkedFramework($0) }),
        .target(name: "NaruCore", path: "Sources/NaruCore"),
        .target(name: "NaruHostTuning", dependencies: ["NaruCore"], path: "Sources/NaruHostTuning"),
        .target(name: "NaruRender", dependencies: ["NaruCore"], path: "Sources/NaruRender"),
        .target(name: "NaruSession", dependencies: ["NaruEngine", "NaruCore", "NaruRender", "NaruHostTuning"], path: "Sources/NaruSession"),
        .target(name: "HDRFeed", dependencies: ["NaruEngine", "FreeRDP"], path: "Sources/HDRFeed",
                cSettings: [.unsafeFlags(["-Wno-deprecated-declarations", "-I", here + "/Sources/NaruEngine/include"]
                    + ["session", "input", "graphics", "clipboard", "channels"].flatMap { ["-I", here + "/Sources/NaruEngine/" + $0] })]),
        .executableTarget(name: "HDRPresent", dependencies: ["NaruSession", "NaruRender", "NaruCore", "NaruEngine", "HDRFeed"], path: "Sources/HDRPresent"),
    ]
)
