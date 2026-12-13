// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VividStudio",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "VividStudio", targets: ["VividStudio"])
    ],
    targets: [
        .target(
            name: "VividStudioCore",
            path: "Sources/VividStudio",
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
            name: "VividStudio",
            dependencies: ["VividStudioCore"],
            path: "Sources/VividStudioApp"
        ),
        .executableTarget(
            name: "VividStudioVerify",
            dependencies: ["VividStudioCore"],
            path: "Sources/VividStudioVerify"
        )
    ]
)
