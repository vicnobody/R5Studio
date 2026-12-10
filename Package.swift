// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "R5Studio",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "R5Studio", targets: ["R5Studio"])
    ],
    targets: [
        .target(
            name: "R5StudioCore",
            path: "Sources/R5Studio",
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreImage"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("CoreML"),
                .linkedFramework("Vision"),
                .linkedFramework("IOKit"),
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "R5Studio",
            dependencies: ["R5StudioCore"],
            path: "Sources/R5StudioApp"
        ),
        .executableTarget(
            name: "R5StudioVerify",
            dependencies: ["R5StudioCore"],
            path: "Sources/R5StudioVerify"
        )
    ]
)
