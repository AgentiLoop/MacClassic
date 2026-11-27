// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacClassic",
    platforms: [.macOS(.v13)],
    products: [.library(name: "MacClassicCore", targets: ["MacClassicCore"])],
    dependencies: [.package(path: "../M68K")],
    targets: [
        .target(name: "MacClassicCore", dependencies: [.product(name: "M68K", package: "M68K")])
    ]
)
