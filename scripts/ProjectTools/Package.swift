// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ProjectTools",
    platforms: [.macOS("15.0")],
    dependencies: [.package(path: "../../macos/Native")],
    targets: [
        .executableTarget(name: "ProjectTool", dependencies: [.product(name: "CSystemArchive", package: "Native")]),
        .testTarget(name: "ProjectToolTests", dependencies: ["ProjectTool"]),
    ]
)
