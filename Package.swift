// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Mado",
    platforms: [.macOS(.v13), .iOS(.v16), .visionOS(.v1)],
    products: [
        .library(name: "Mado", targets: ["Mado"]),
        .executable(name: "MadoDemo", targets: ["MadoDemo"]),
    ],
    targets: [
        .systemLibrary(name: "CX11", pkgConfig: "x11", providers: [
            .apt(["libx11-dev", "libxrandr-dev", "libx11-xcb-dev", "libxcb1-dev", "libxcb-randr0-dev",
                  "libxi-dev", "libxext-dev", "libxcursor-dev"]),
        ]),
        .systemLibrary(name: "CMadoAndroid"),
        .systemLibrary(name: "CWeb"),
        .target(name: "CWindows", linkerSettings: [
            .linkedLibrary("ole32"), .linkedLibrary("uuid"), .linkedLibrary("shell32"),
        ]),
        .target(name: "CWayland", linkerSettings: [
            .linkedLibrary("wayland-client"), .linkedLibrary("wayland-cursor"), .linkedLibrary("xkbcommon"),
            .linkedLibrary("cairo"),
        ]),
        .target(name: "CWaylandDemo", linkerSettings: [.linkedLibrary("wayland-client")]),
        .target(name: "Mado", dependencies: [
            .target(name: "CX11", condition: .when(platforms: [.linux])),
            .target(name: "CMadoAndroid", condition: .when(platforms: [.android])),
            .target(name: "CWeb", condition: .when(platforms: [.wasi])),
            .target(name: "CWayland", condition: .when(platforms: [.linux])),
            .target(name: "CWindows", condition: .when(platforms: [.windows])),
        ]),
        .testTarget(name: "MadoTests", dependencies: ["Mado"]),
        .executableTarget(name: "MadoDemo", dependencies: [
            "Mado", .target(name: "CWaylandDemo", condition: .when(platforms: [.linux])),
        ]),
        .testTarget(name: "MadoTests", dependencies: ["Mado"]),
    ]
)
