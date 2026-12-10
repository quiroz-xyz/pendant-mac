// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PendantApp",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "1.1.0"),
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.0"),
    ],
    targets: [
        // The pendant's Bluetooth protocol and audio handling in plain Swift,
        // with no dependencies, so it can be shared with an iPhone app.
        .target(name: "PendantKit", path: "Sources/PendantKit"),
        .executableTarget(name: "PendantKitCheck", dependencies: ["PendantKit"], path: "Sources/PendantKitCheck"),
        .executableTarget(name: "PendantApp", dependencies: ["PendantKit"], path: "Sources/PendantApp"),
        // Separate command-line tool so transcription runs in its own
        // low-priority process and frees its memory when it finishes.
        .executableTarget(
            name: "PendantTranscribe",
            dependencies: [
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/PendantTranscribe"
        ),
    ]
)
