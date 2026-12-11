// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SideWireMac",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "SideWireMac", targets: ["SideWireMac"])
    ],
    targets: [
        .target(
            name: "CGVirtualDisplayShim",
            path: "Sources/CGVirtualDisplayShim",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Foundation")
            ]
        ),
        .executableTarget(
            name: "SideWireMac",
            dependencies: ["CGVirtualDisplayShim"],
            path: "Sources/SideWireMac",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Metal")
            ]
        )
    ]
)
