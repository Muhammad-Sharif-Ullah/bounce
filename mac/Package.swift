// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DroidBridge",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "DroidBridgeCore", targets: ["DroidBridgeCore"]),
        .executable(name: "droidbridge", targets: ["droidbridge"]),
        .executable(name: "DroidBridgeMenu", targets: ["DroidBridgeMenu"]),
    ],
    targets: [
        .target(name: "DroidBridgeCore"),
        .executableTarget(name: "droidbridge", dependencies: ["DroidBridgeCore"]),
        .executableTarget(name: "DroidBridgeMenu", dependencies: ["DroidBridgeCore"]),
    ]
)
