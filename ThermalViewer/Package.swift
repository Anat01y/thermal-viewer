// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "ThermalViewer",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "P09USB",
            path: "Sources/P09USB",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]
        ),
        .executableTarget(
            name: "ThermalViewer",
            dependencies: ["P09USB"],
            path: "Sources/ThermalViewer",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOKit"),
            ]
        )
    ]
)
