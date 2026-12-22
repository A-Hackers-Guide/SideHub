// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SideHubHelper",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "SideHubHelper",
            path: "Sources/SideHubHelper",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
