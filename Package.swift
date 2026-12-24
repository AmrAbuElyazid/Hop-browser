// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Hop",
    platforms: [.macOS(.v27)],
    dependencies: [
        // Updates (see Sources/Hop/App/Updates.swift). Pinned: build.sh trims and
        // re-signs the framework, and release.sh uses this release's own tools.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1"),
    ],
    targets: [
        // Hop's JSON viewer's index: pure Foundation, off the main thread.
        // Always optimized: its byte-by-byte loops run some 25 times slower
        // unoptimized, which would make a 5 GB file take minutes to open in
        // a debug build instead of seconds.
        .target(
            name: "HopJSON",
            path: "Sources/HopJSON",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-O"]),
            ]
        ),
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
                "HopJSON",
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
            name: "HopJSONTests",
            dependencies: ["HopJSON"],
            path: "Tests/HopJSONTests",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
        .testTarget(
            name: "HopTests",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle"),
                "Hop",
                "HopJSON",
            ],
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
        .testTarget(
            name: "HopCLITests",
            dependencies: ["HopAgent", "hop-cli"],
            path: "Tests/HopCLITests",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
