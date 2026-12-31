// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MercuryCore",
    platforms: [.iOS(.v17), .macOS(.v14), .visionOS(.v2)],
    products: [
        .library(name: "ChatCore", targets: ["ChatCore"]),
        .library(name: "GadgetCore", targets: ["GadgetCore"]),
    ],
    dependencies: [
        // The shared Chat/Voice protocol kit. Pinned exactly: bump it
        // deliberately, together with the app's own package reference in
        // project.yml, so both resolve to the same version.
        .package(url: "https://github.com/angel12/mercurykit", revision: "f14da7b9bd53b19ecb8caab664913379b5f6b592"),
    ],
    targets: [
        .target(
            name: "ChatCore",
            dependencies: [.product(name: "MercuryKit", package: "mercurykit")]),
        .testTarget(
            name: "ChatCoreTests",
            dependencies: ["ChatCore", .product(name: "MercuryKit", package: "mercurykit")]),
        // Hermes Gadget over Bluetooth: console wire format, status models and
        // the central/link protocols. Foundation only, so it tests on any host.
        .target(name: "GadgetCore"),
        // Fixtures/relay-vectors.json is a copy of the SDK's docs/relay-vectors.json.
        .testTarget(name: "GadgetCoreTests", dependencies: ["GadgetCore"], resources: [.copy("Fixtures")]),
    ]
)
