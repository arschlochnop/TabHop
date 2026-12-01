// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TabHop",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .library(name: "TabHopCore", targets: ["TabHopCore"]),
        .library(name: "TabHopPrivateAPI", targets: ["TabHopPrivateAPI"]),
        .library(name: "TabHopSystem", targets: ["TabHopSystem"]),
        .executable(name: "TabHop", targets: ["TabHop"]),
    ],
    targets: [
        .target(
            name: "TabHopCore",
            dependencies: []
        ),
        .target(
            name: "TabHopPrivateAPI",
            dependencies: ["TabHopCore"],
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
            ]
        ),
        .target(
            name: "TabHopSystem",
            dependencies: ["TabHopCore", "TabHopPrivateAPI"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .executableTarget(
            name: "TabHop",
            dependencies: ["TabHopCore", "TabHopPrivateAPI", "TabHopSystem"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
            ]
        ),
        .testTarget(
            name: "TabHopCoreTests",
            dependencies: ["TabHopCore"]
        ),
    ]
)
