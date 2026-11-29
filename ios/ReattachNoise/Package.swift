// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ReattachNoise",
    platforms: [.iOS(.v17), .macOS(.v14), .watchOS(.v10)],
    products: [
        .library(name: "ReattachNoise", targets: ["ReattachNoise"]),
    ],
    targets: [
        .target(name: "ReattachNoise"),
        .testTarget(
            name: "ReattachNoiseTests",
            dependencies: ["ReattachNoise"],
            resources: [.copy("Resources")]
        ),
    ]
)
