// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MadoAndroidExample",
    products: [.library(name: "MadoAndroidDemo", type: .dynamic, targets: ["MadoAndroidDemo"])],
    dependencies: [.package(path: "..")],
    targets: [
        .systemLibrary(name: "CAndroidDemo"),
        .target(name: "MadoAndroidDemo", dependencies: [.product(name: "Mado", package: "mado"), "CAndroidDemo"]),
    ]
)
