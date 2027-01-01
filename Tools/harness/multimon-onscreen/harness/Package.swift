// swift-tools-version: 5.10
import PackageDescription
let fw = ["Accelerate","AppKit","AudioToolbox","AVFoundation","Carbon","CoreAudio","CoreFoundation","CoreGraphics","CoreMedia","CoreVideo","ImageIO","IOKit","PCSC","Security","SystemConfiguration","UniformTypeIdentifiers","VideoToolbox","Metal","IOSurface"]
let package = Package(
    name: "MMTest",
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
        .executableTarget(name: "MMTest", dependencies: ["NaruSession", "NaruRender", "NaruCore", "NaruEngine"], path: "Sources/MMTest"),
    ]
)
