// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "V2rayMNative",
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "V2rayM", targets: ["V2rayM"]),
        .executable(name: "V2rayMHelper", targets: ["V2rayMHelper"]),
        .library(name: "CSystemArchive", targets: ["CSystemArchive"]),
        .library(name: "TunShared", targets: ["TunShared"]),
    ],
    targets: [
        .systemLibrary(name: "CSystemArchive"),
        .target(name: "CTunDevice"),
        .target(name: "TunShared"),
        .target(name: "TunNetworkControl", dependencies: ["TunShared", "CTunDevice"]),
        .executableTarget(name: "V2rayMHelper", dependencies: ["TunShared", "TunNetworkControl"]),
        .target(name: "V2rayMDomain"),
        .target(name: "V2rayMApplication", dependencies: ["V2rayMDomain"]),
        .target(name: "V2rayMKit", dependencies: ["CSystemArchive", "V2rayMDomain", "V2rayMApplication", "TunShared"], resources: [.copy("RuntimeDefaults")]),
        .executableTarget(name: "V2rayM", dependencies: ["V2rayMKit"], resources: [.copy("Resources/Fonts"), .copy("Resources/Navigation"), .copy("Resources/Dashboard"), .copy("Resources/Controls")]),
        .executableTarget(name: "V2rayMCheck", dependencies: ["V2rayMKit"]),
        .testTarget(name: "TunSharedTests", dependencies: ["TunShared", "TunNetworkControl"]),
        .testTarget(name: "V2rayMKitTests", dependencies: ["V2rayMKit", "V2rayMDomain"], resources: [.copy("Fixtures")]),
        .testTarget(name: "V2rayMApplicationTests", dependencies: ["V2rayMApplication"]),
        .testTarget(name: "V2rayMRenderingTests", dependencies: ["V2rayM"]),
    ]
)
