// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacClassic",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "MacClassicCore", targets: ["MacClassicCore"]),
        .executable(name: "MacClassicProbe", targets: ["MacClassicProbe"])
    ],
    dependencies: [.package(path: "../M68K")],
    targets: [
        .target(name: "MacClassicCore", dependencies: [.product(name: "M68K", package: "M68K")]),
        .executableTarget(name: "MacClassicProbe", dependencies: ["MacClassicCore"]),
        .testTarget(name: "MacClassicCoreTests", dependencies: ["MacClassicCore"])
    ]
)
