// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AIR",
    defaultLocalization: "en",
    platforms: [.macOS("15.0"), .iOS("18.0")],
    products: [
        .library(name: "Tracker", targets: ["Tracker"]),
        .library(name: "ISRCResolver", targets: ["ISRCResolver"]),
        .library(name: "MusicUser", targets: ["MusicUser"]),
        .library(name: "Pipeline", targets: ["Pipeline"]),
        .library(name: "MusicKitBridge", targets: ["MusicKitBridge"]),
        .library(name: "AIRStrings", targets: ["AIRStrings"]),
        .library(name: "AIRCore", targets: ["AIRCore"]),
        .library(name: "AIRUI", targets: ["AIRUI"]),
        .library(name: "AdapterSource", targets: ["AdapterSource"]),
    ],
    targets: [
        .target(name: "MusicKitBridge", dependencies: ["ISRCResolver"], path: "Sources/MusicKitBridge"),
        .target(name: "AIRStrings", path: "Sources/AIRStrings", resources: [.process("Resources")]),
        .testTarget(name: "AIRStringsTests", dependencies: ["AIRStrings"], path: "Tests/AIRStringsTests"),
        .target(name: "AIRCore", dependencies: ["Tracker", "ISRCResolver", "MusicUser", "Pipeline", "AIRStrings", "MusicKitBridge"], path: "Sources/AIRCore"),
        .target(name: "AIRUI", dependencies: ["AIRCore", "AIRStrings", "Tracker", "Pipeline"], path: "Sources/AIRUI"),
        .executableTarget(name: "ui-preview", dependencies: ["AIRUI", "AIRCore", "Tracker", "Pipeline"], path: "Sources/ui-preview"),
        .target(name: "AdapterSource", dependencies: ["Tracker", "AIRCore", "AIRStrings"], path: "Sources/AdapterSource"),
        .testTarget(name: "AIRUITests", dependencies: ["AIRUI", "Tracker", "Pipeline"], path: "Tests/AIRUITests"),
        .testTarget(name: "AIRCoreTests", dependencies: ["AIRCore", "AdapterSource", "Tracker", "Pipeline", "ISRCResolver", "MusicUser"], path: "Tests/AIRCoreTests"),
        .executableTarget(name: "spike-logger", path: "Sources/spike-logger"),
        .target(name: "Tracker", path: "Sources/Tracker"),
        .target(name: "ISRCResolver", path: "Sources/ISRCResolver"),
        .target(name: "MusicUser", dependencies: ["ISRCResolver"], path: "Sources/MusicUser"),
        .executableTarget(name: "air-auth", dependencies: ["MusicUser", "ISRCResolver", "Pipeline"], path: "Sources/air-auth"),
        .executableTarget(name: "air-probe", dependencies: ["MusicUser", "ISRCResolver", "Tracker"], path: "Sources/air-probe"),
        .testTarget(name: "MusicUserTests", dependencies: ["MusicUser", "ISRCResolver"], path: "Tests/MusicUserTests"),
        .target(name: "Pipeline", dependencies: ["Tracker", "ISRCResolver", "MusicUser"], path: "Sources/Pipeline"),
        .testTarget(name: "PipelineTests", dependencies: ["Pipeline", "Tracker", "ISRCResolver", "MusicUser"], path: "Tests/PipelineTests"),
        .executableTarget(name: "dry-run", dependencies: ["Tracker", "ISRCResolver"], path: "Sources/dry-run"),
        .executableTarget(name: "resolve-isrc", dependencies: ["Tracker", "ISRCResolver"], path: "Sources/resolve-isrc"),
        .executableTarget(name: "air-live", dependencies: ["Tracker", "ISRCResolver", "MusicUser", "Pipeline", "AIRCore", "AdapterSource"], path: "Sources/air-live"),
        .testTarget(name: "ISRCResolverTests", dependencies: ["ISRCResolver"], path: "Tests/ISRCResolverTests"),
        .testTarget(
            name: "TrackerTests",
            dependencies: ["Tracker"],
            path: "Tests/TrackerTests",
            resources: [.copy("Fixtures")]
        ),
    ]
)
