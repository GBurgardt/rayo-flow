// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "RayoFlow",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "RayoFlow",
            path: "Sources/RayoFlow",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Carbon")
            ]
        )
    ]
)
