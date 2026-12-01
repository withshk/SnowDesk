// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SnowDesk",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "SnowDesk", targets: ["SnowDesk"])
    ],
    targets: [
        .executableTarget(
            name: "SnowDesk",
            path: "Sources/SnowDesk",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("Metal"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon")
            ]
        )
    ]
)
