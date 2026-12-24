// swift-tools-version: 6.0
import PackageDescription
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let native = "\(root)/.build/native/lib"
let package = Package(
    name: "DayScribe",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "DayScribe", targets: ["DayScribe"])],
    targets: [
        .target(name: "WhisperBridge", cxxSettings: [
            .unsafeFlags(["-I\(root)/.vendor/whisper.cpp/include", "-I\(root)/.vendor/whisper.cpp/ggml/include"])
        ], linkerSettings: [
            .unsafeFlags(["-L\(native)"]),
            .linkedLibrary("whisper"), .linkedLibrary("ggml"), .linkedLibrary("ggml-base"),
            .linkedLibrary("ggml-cpu"), .linkedLibrary("ggml-metal"), .linkedLibrary("ggml-blas"),
            .linkedFramework("Accelerate"), .linkedFramework("Metal"), .linkedFramework("Foundation")
        ]),
        .target(name: "DayScribeCore", dependencies: ["WhisperBridge"]),
        .executableTarget(name: "DayScribe", dependencies: ["DayScribeCore"], linkerSettings: [
            .linkedFramework("AppKit"), .linkedFramework("Carbon"),
            .linkedFramework("AVFoundation"), .linkedFramework("UserNotifications"),
            .linkedFramework("ServiceManagement"), .linkedFramework("Network"),
            .linkedFramework("Security")
        ]),
        .testTarget(name: "DayScribeCoreTests", dependencies: ["DayScribeCore"]),
        // The updater and its install gate, from the app target (no window is shown).
        .testTarget(name: "DayScribeTests", dependencies: ["DayScribe", "DayScribeCore"])
    ],
    cxxLanguageStandard: .cxx17
)
