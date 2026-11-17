// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Ark",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "Ark",
            path: "Sources/Ark",
            swiftSettings: [
                // The whole app is interface and WebKit, both main-thread by nature.
                .defaultIsolation(MainActor.self),
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
