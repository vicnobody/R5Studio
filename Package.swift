// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PhotoStudio",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "PhotoStudio", targets: ["PhotoStudio"])
    ],
    targets: [
        .target(
            name: "PhotoStudioCore",
            path: "Sources/PhotoStudio",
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
            name: "PhotoStudio",
            dependencies: ["PhotoStudioCore"],
            path: "Sources/PhotoStudioApp"
        ),
        .executableTarget(
            name: "PhotoStudioVerify",
            dependencies: ["PhotoStudioCore"],
            path: "Sources/PhotoStudioVerify"
        )
    ]
)
