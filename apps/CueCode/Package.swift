// swift-tools-version: 5.9
import PackageDescription

// Portable model tests run with SwiftPM. The Xcode scheme also runs the
// AVFoundation renderer and media workflow tests inside the iOS application.
let package = Package(
    name: "CueCodeCore",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [.library(name: "CueCodeCore", targets: ["CueCodeCore"])],
    targets: [
        .target(name: "CueCodeLTC", path: "CoreC", publicHeadersPath: "include"),
        .target(name: "CueCodeCore", dependencies: ["CueCodeLTC"], path: "Core"),
        .testTarget(name: "CueCodeCoreTests", dependencies: ["CueCodeCore"], path: "Tests", exclude: ["test_ltc.py"])
    ],
    swiftLanguageVersions: [.v5]
)

