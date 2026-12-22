// swift-tools-version: 6.0
// SideHubJIT: StikDebug's on-device JIT engine (AGPL-3.0, github.com/StephenDev0/StikDebug)
// packaged as a library so the hub can enable JIT for apps it runs itself.
import PackageDescription

let package = Package(
    name: "SideHubJIT",
    defaultLocalization: "en",
    platforms: [.iOS("17.4")],
    products: [
        .library(name: "SideHubJIT", targets: ["SideHubJIT"]),
    ],
    dependencies: [
        .package(path: "../Vendor/SideSign"),
    ],
    targets: [
        .binaryTarget(name: "idevice", path: "Vendor/idevice.xcframework"),
        .target(
            name: "SideHubJIT",
            dependencies: ["idevice", .product(name: "SideSign", package: "SideSign")],
            path: "StikDebug",
            exclude: [
                "App",                      // StikDebug's own @main app, intents and bootstrapping
                "Views",                    // StikDebug's screens (the hub has its own UI)
                "JSSupport/ScriptEditorView.swift",
                "JSSupport/ScriptListView.swift",
                "Features/InstalledApps",
                "Features/Home",
                "Support/DeviceConnectionStatusView.swift",
                "Assets.xcassets",
                "StikDebug.icon",
                "Info.plist",
                "StikDebug.entitlements",
                "Localizable.xcstrings",
            ],
            resources: [
                .copy("Scripts"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ],
            linkerSettings: [
                .linkedFramework("Network"),
                .linkedFramework("JavaScriptCore"),
                .linkedLibrary("c++"),
            ]
        ),
    ]
)
