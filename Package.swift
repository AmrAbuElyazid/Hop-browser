// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Hop",
    platforms: [.macOS(.v26)],
    dependencies: [
        // Updates (see Sources/Hop/App/Updates.swift). Pinned: build.sh trims and
        // re-signs the framework, and release.sh uses this release's own tools.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .executableTarget(
            name: "Hop",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/Hop",
            swiftSettings: [
                // The whole app is interface and WebKit, both main-thread by nature.
                .defaultIsolation(MainActor.self),
                .swiftLanguageMode(.v5),
            ]
        ),
        // Logic that needs no screen: `swift test`. Interface behaviour is
        // tested by driving the app (Scripts/drive.sh Tests/UI/*.hop).
        .testTarget(
            name: "HopTests",
            dependencies: ["Hop"],
            path: "Tests/HopTests",
            swiftSettings: [
                .defaultIsolation(MainActor.self),
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
