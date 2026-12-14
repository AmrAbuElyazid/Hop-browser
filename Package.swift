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
        .target(
            name: "HopAgent",
            path: "Sources/HopAgent",
            swiftSettings: [
                .defaultIsolation(MainActor.self),
                .swiftLanguageMode(.v5),
            ]
        ),
        .executableTarget(
            name: "Hop",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle"),
                "HopAgent",
            ],
            path: "Sources/Hop",
            swiftSettings: [
                // The whole app is interface and WebKit, both main-thread by nature.
                .defaultIsolation(MainActor.self),
                .swiftLanguageMode(.v5),
            ]
        ),
        .executableTarget(
            // Named `hop-cli` so it never collides with `Hop` on case-insensitive macOS APFS;
            // build.sh bundles it at Hop.app/Contents/Helpers/hop.
            name: "hop-cli",
            dependencies: ["HopAgent"],
            path: "Sources/HopCLI",
            swiftSettings: [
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
        .testTarget(
            name: "HopAgentTests",
            dependencies: ["HopAgent"],
            path: "Tests/HopAgentTests",
            swiftSettings: [
                .defaultIsolation(MainActor.self),
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
