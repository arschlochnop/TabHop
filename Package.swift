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
    dependencies: [
        .package(url: "https://github.com/arschlochnop/MacAppShell.git", from: "1.0.0"),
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
            ]
        ),
        .executableTarget(
            name: "TabHop",
            dependencies: [
                "TabHopCore",
                "TabHopPrivateAPI",
                "TabHopSystem",
                .product(name: "MacAppShell", package: "MacAppShell"),
                .product(name: "MacAppShellCore", package: "MacAppShell"),
            ],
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
