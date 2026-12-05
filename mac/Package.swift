// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Bounce",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "BounceCore", targets: ["BounceCore"]),
        .executable(name: "bounce", targets: ["bounce"]),
        .executable(name: "BounceMenu", targets: ["BounceMenu"]),
    ],
    targets: [
        .target(name: "BounceCore"),
        .executableTarget(name: "bounce", dependencies: ["BounceCore"]),
        .executableTarget(name: "BounceMenu", dependencies: ["BounceCore"]),
        .testTarget(name: "BounceCoreTests", dependencies: ["BounceCore"]),
    ]
)
