// swift-tools-version: 6.2
import PackageDescription

// SPIKE ghost text: 善解灰字.xpc, the model service inside the development build (scripts/spike-screen.sh). A package of its own, so that
// `make bundle`, the tests of the input method and the release never fetch or compile MLX.
let package = Package(
    name: "GhostModel",
    platforms: [.macOS("14.0")],
    // No traits: JACCL is for several Macs together.
    dependencies: [.package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.33.1", traits: [])],
    targets: [
        .target(name: "GhostWire"),
        .target(name: "GhostEngine", dependencies: ["GhostWire", .product(name: "MLX", package: "mlx-swift")]),
        .executableTarget(name: "GhostService", dependencies: ["GhostWire", "GhostEngine"]),
        .executableTarget(name: "GhostBench", dependencies: ["GhostEngine"]),
        .testTarget(name: "GhostEngineTests", dependencies: ["GhostEngine"], exclude: ["reference.json"]),
    ]
)
