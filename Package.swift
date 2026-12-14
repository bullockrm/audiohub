// swift-tools-version:5.9
// Builds the AudioHub app with the Command Line Tools alone (no Xcode). The Makefile wraps the
// result into AudioHub.app and builds the Core Audio driver; use `make`, not `swift build`, to get an app.
import PackageDescription

let package = Package(
    name: "AudioHub",
    platforms: [.macOS("14.2")],
    targets: [
        // Realtime DSP in plain C11 (also compiled by scripts/test_dsp.sh on any platform).
        .target(
            name: "AHDSP",
            path: "DSP",
            exclude: ["tests"],
            sources: ["AHDSP.c"],
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "AudioHub",
            dependencies: ["AHDSP"],
            path: "App",
            exclude: ["Resources"],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
    ]
)
