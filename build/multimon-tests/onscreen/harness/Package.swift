// swift-tools-version: 5.10
import PackageDescription
let fw = ["Accelerate","AppKit","AudioToolbox","AVFoundation","Carbon","CoreAudio","CoreFoundation","CoreGraphics","CoreMedia","CoreVideo","ImageIO","IOKit","PCSC","Security","SystemConfiguration","UniformTypeIdentifiers","VideoToolbox","Metal","IOSurface"]
let package = Package(
    name: "MMTest",
    platforms: [.macOS(.v14)],
    targets: [
        .binaryTarget(name: "FreeRDP", path: "Frameworks/FreeRDP.xcframework"),
        .target(name: "NaruRDP", dependencies: ["FreeRDP"], path: "Sources/NaruRDP",
                cSettings: [.headerSearchPath("session"), .headerSearchPath("input"), .headerSearchPath("graphics"), .headerSearchPath("clipboard"), .headerSearchPath("channels"), .unsafeFlags(["-Wno-deprecated-declarations", "-fobjc-arc"])],
                linkerSettings: ["z","cups"].map { .linkedLibrary($0) } + fw.map { .linkedFramework($0) }),
        .target(name: "NaruModel", path: "Sources/NaruModel"),
        .target(name: "NaruSession", dependencies: ["NaruRDP", "NaruModel"], path: "Sources/NaruSession"),
        .executableTarget(name: "MMTest", dependencies: ["NaruSession", "NaruModel", "NaruRDP"], path: "Sources/MMTest"),
    ]
)
