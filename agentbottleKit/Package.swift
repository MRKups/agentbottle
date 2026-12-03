// swift-tools-version: 6.2
import PackageDescription

let commonSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
    name: "agentbottleKit",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "AgentBottleContracts", targets: ["AgentBottleContracts"]),
        .library(name: "AgentBottleRecipes", targets: ["AgentBottleRecipes"]),
        .library(name: "AgentBottleRuntime", targets: ["AgentBottleRuntime"]),
        .library(name: "AgentBottleStorage", targets: ["AgentBottleStorage"]),
        .library(name: "AgentBottleCore", targets: ["AgentBottleCore"]),
        .library(name: "agentbottleKit", targets: ["agentbottleKit"]),
    ],
    targets: [
        .target(
            name: "AgentBottleContracts",
            dependencies: [],
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "AgentBottleRecipes",
            dependencies: ["AgentBottleContracts"],
            exclude: [
                "Artwork/AppIcon.svg",
                "Artwork/Assets.xcassets",
                "Artwork/CatalogSources",
                "Artwork/ReadmeScreenshots",
            ],
            resources: [
                .copy("BuildRecipes"),
                .copy("Artwork/CatalogIcons"),
            ],
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "AgentBottleRuntime",
            dependencies: ["AgentBottleContracts"],
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "AgentBottleStorage",
            dependencies: ["AgentBottleContracts"],
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "AgentBottleCore",
            dependencies: ["AgentBottleContracts"],
            swiftSettings: commonSwiftSettings
        ),
        .target(
            name: "agentbottleKit",
            dependencies: [
                "AgentBottleContracts",
                "AgentBottleRecipes",
                "AgentBottleRuntime",
                "AgentBottleStorage",
                "AgentBottleCore",
            ],
            swiftSettings: commonSwiftSettings
        ),
        .executableTarget(
            name: "agentbottleKitLockTestHelper",
            dependencies: ["AgentBottleContracts", "AgentBottleStorage"],
            swiftSettings: commonSwiftSettings
        ),
        .testTarget(
            name: "agentbottleKitTests",
            dependencies: [
                "AgentBottleContracts",
                "AgentBottleRecipes",
                "AgentBottleRuntime",
                "AgentBottleStorage",
                "AgentBottleCore",
                "agentbottleKit",
                "agentbottleKitLockTestHelper",
            ],
            swiftSettings: commonSwiftSettings
        ),
    ]
)
