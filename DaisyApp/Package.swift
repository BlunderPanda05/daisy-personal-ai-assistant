// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DaisyApp",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Daisy", targets: ["Daisy"])
    ],
    targets: [
        .executableTarget(
            name: "Daisy",
            path: "Sources/Daisy",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Vision"),
                .linkedFramework("Speech"),
                .linkedFramework("Carbon"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreImage"),
                .linkedFramework("Security")
            ]
        )
    ]
)
