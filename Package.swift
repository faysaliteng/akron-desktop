// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AkronDesktop",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "AkronCore",
            targets: ["AkronCore"]
        ),
        .executable(
            name: "AkronDesktop",
            targets: ["AkronDesktop"]
        ),
        .executable(
            name: "akronctl",
            targets: ["akronctl"]
        )
    ],
    targets: [
        .target(
            name: "AkronCore",
            dependencies: [],
            linkerSettings: [
                .linkedFramework("Virtualization"),
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Foundation"),
                .linkedFramework("IOKit"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("QuartzCore"),
                .linkedLibrary("z")
            ]
        ),
        .executableTarget(
            name: "AkronDesktop",
            dependencies: ["AkronCore"],
            linkerSettings: [
                .linkedFramework("Virtualization"),
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("IOKit"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("WebKit")
            ]
        ),
        .executableTarget(
            name: "akronctl",
            dependencies: ["AkronCore"],
            linkerSettings: [
                .linkedFramework("Virtualization"),
                .linkedFramework("Foundation"),
                .linkedFramework("IOKit")
            ]
        ),
        .testTarget(
            name: "AkronCoreTests",
            dependencies: ["AkronCore"]
        )
    ]
)
