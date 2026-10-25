// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Melodiniq",
    defaultLocalization: "en",
    platforms: [.macOS("15.0"), .iOS("18.0")],
    products: [
        .library(name: "Tracker", targets: ["Tracker"]),
        .library(name: "ISRCResolver", targets: ["ISRCResolver"]),
        .library(name: "MusicUser", targets: ["MusicUser"]),
        .library(name: "Pipeline", targets: ["Pipeline"]),
        .library(name: "MusicKitBridge", targets: ["MusicKitBridge"]),
        .library(name: "MelodiniqStrings", targets: ["MelodiniqStrings"]),
        .library(name: "MelodiniqCore", targets: ["MelodiniqCore"]),
        .library(name: "MelodiniqUI", targets: ["MelodiniqUI"]),
        .library(name: "AdapterSource", targets: ["AdapterSource"]),
        .library(name: "SystemPlayerSource", targets: ["SystemPlayerSource"]),
    ],
    targets: [
        .target(name: "MusicKitBridge", dependencies: ["ISRCResolver"], path: "Sources/MusicKitBridge"),
        .target(name: "MelodiniqStrings", path: "Sources/MelodiniqStrings", resources: [.process("Resources")]),
        .testTarget(name: "MelodiniqStringsTests", dependencies: ["MelodiniqStrings"], path: "Tests/MelodiniqStringsTests"),
        .target(name: "MelodiniqCore", dependencies: ["Tracker", "ISRCResolver", "MusicUser", "Pipeline", "MelodiniqStrings", "MusicKitBridge"], path: "Sources/MelodiniqCore"),
        .target(name: "MelodiniqUI", dependencies: ["MelodiniqCore", "MelodiniqStrings", "Tracker", "Pipeline"], path: "Sources/MelodiniqUI"),
        .executableTarget(name: "ui-preview", dependencies: ["MelodiniqUI", "MelodiniqCore", "Tracker", "Pipeline"], path: "Sources/ui-preview"),
        .target(name: "AdapterSource", dependencies: ["Tracker", "MelodiniqCore", "MelodiniqStrings"], path: "Sources/AdapterSource"),
        // iOS only (MediaPlayer); compiles to nothing on macOS so `swift build` stays green.
        .target(name: "SystemPlayerSource", dependencies: ["Tracker", "MelodiniqCore", "MelodiniqStrings", "Pipeline"], path: "Sources/SystemPlayerSource"),
        .testTarget(name: "MelodiniqUITests", dependencies: ["MelodiniqUI", "Tracker", "Pipeline"], path: "Tests/MelodiniqUITests"),
        .testTarget(name: "MelodiniqCoreTests", dependencies: ["MelodiniqCore", "AdapterSource", "Tracker", "Pipeline", "ISRCResolver", "MusicUser"], path: "Tests/MelodiniqCoreTests"),
        .executableTarget(name: "spike-logger", path: "Sources/spike-logger"),
        .target(name: "Tracker", path: "Sources/Tracker"),
        .target(name: "ISRCResolver", path: "Sources/ISRCResolver"),
        .target(name: "MusicUser", dependencies: ["ISRCResolver"], path: "Sources/MusicUser"),
        .executableTarget(name: "melodiniq-auth", dependencies: ["MusicUser", "ISRCResolver", "Pipeline"], path: "Sources/melodiniq-auth"),
        .executableTarget(name: "melodiniq-probe", dependencies: ["MusicUser", "ISRCResolver", "Tracker"], path: "Sources/melodiniq-probe"),
        .testTarget(name: "MusicUserTests", dependencies: ["MusicUser", "ISRCResolver"], path: "Tests/MusicUserTests"),
        .target(name: "Pipeline", dependencies: ["Tracker", "ISRCResolver", "MusicUser"], path: "Sources/Pipeline"),
        .testTarget(name: "PipelineTests", dependencies: ["Pipeline", "Tracker", "ISRCResolver", "MusicUser"], path: "Tests/PipelineTests"),
        .executableTarget(name: "dry-run", dependencies: ["Tracker", "ISRCResolver"], path: "Sources/dry-run"),
        .executableTarget(name: "resolve-isrc", dependencies: ["Tracker", "ISRCResolver"], path: "Sources/resolve-isrc"),
        .executableTarget(name: "melodiniq-live", dependencies: ["Tracker", "ISRCResolver", "MusicUser", "Pipeline", "MelodiniqCore", "AdapterSource"], path: "Sources/melodiniq-live"),
        .testTarget(name: "ISRCResolverTests", dependencies: ["ISRCResolver"], path: "Tests/ISRCResolverTests"),
        .testTarget(
            name: "TrackerTests",
            dependencies: ["Tracker"],
            path: "Tests/TrackerTests",
            resources: [.copy("Fixtures")]
        ),
    ]
)
