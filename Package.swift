// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MDViewer",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-markdown.git", branch: "main"),
    ],
    targets: [
        // Thin entry point. Holds only the @main App and its Scenes.
        .executableTarget(
            name: "MDViewer",
            dependencies: ["AppCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Everything else. Lives in a library so it can be unit tested.
        .target(
            name: "AppCore",
            dependencies: [.product(name: "Markdown", package: "swift-markdown")],
            resources: [.copy("Resources")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AppCoreTests",
            dependencies: ["AppCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
