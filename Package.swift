// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DotaGankSense",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "DotaGankSense", targets: ["DotaGankSense"])
    ],
    targets: [
        .target(
            name: "GankCoreCpp",
            path: "Sources/GankCoreCpp",
            sources: [
                "src/minimap_tracker.cpp",
                "src/risk_engine.cpp",
                "src/c_api.cpp"
            ],
            publicHeadersPath: "include",
            cxxSettings: [
                .unsafeFlags(["-std=c++20", "-O2", "-Wall", "-Wextra"])
            ]
        ),
        .executableTarget(
            name: "DotaGankSense",
            dependencies: ["GankCoreCpp"],
            path: "Sources/DotaGankSense",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Network"),
                .linkedFramework("AVFoundation")
            ]
        ),
        .testTarget(
            name: "DotaGankSenseTests",
            dependencies: ["GankCoreCpp"],
            path: "Tests/DotaGankSenseTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ],
    cxxLanguageStandard: .cxx20
)
