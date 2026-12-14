// swift-tools-version: 6.2
import Foundation
import PackageDescription

// Composition-root package. It depends on the root Minions package by path and pulls in
// mlx-swift-lm (a heavy Metal build). Keeping it separate means the root package's
// `swift build` / `swift test` stay fast and MLX-free; only this package, the minions-mlx CLI
// and the app take on Metal, WebKit and Apple Container. See docs/dev/architecture.md.
let swift6: [SwiftSetting] = [.swiftLanguageMode(.v6)]
// tel-build/tel-ci (D-119, D-122): the app's telemetry-only UI and strings are compiled in only
// when built with MINIONS_DEBUG_TELEMETRY=1 (Scripts/run-app.sh --telemetry), like the root package.
let telemetrySettings: [SwiftSetting] =
    ProcessInfo.processInfo.environment["MINIONS_DEBUG_TELEMETRY"] == "1"
    ? [.define("MINIONS_DEBUG_TELEMETRY")] : []

let package = Package(
    name: "MinionsMLX",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "MinionsMLX", targets: ["MinionsMLX"]),
        // For the xcodegen project, which links products only (the app and CLI import these).
        .library(name: "MinionsContainer", targets: ["MinionsContainer"]),
        .library(name: "MinionsWeb", targets: ["MinionsWeb"]),
        .executable(name: "minions-mlx", targets: ["MinionsMLXCLI"]),
        .executable(name: "MinionsApp", targets: ["MinionsApp"]),
        .executable(name: "MinionsLogReader", targets: ["MinionsLogReader"]),
    ],
    dependencies: [
        .package(name: "Minions", path: ".."),
        .package(url: "https://github.com/ml-explore/mlx-swift", from: "0.33.0"),
        // Qwen3.5 (Models/Qwen35.swift) and the tool-call parsers live here. The FoundationModels
        // trait needs macOS 27 types; off until the floor moves (NOTES.md D-003).
        // D-038 revision (2026-12-14, user): the user's fork, branch `minions-batching` = upstream
        // a390d50 (D-123's pin) + the batching PRs #773..#785 + our Inkling 2 row batching.
        // Back to upstream `from:` the first release that ships batching; then redo the Inkling port.
        .package(
            url: "https://github.com/FiditeNemini/mlx-swift-lm",
            revision: "adb6f08637920dc405efab37139632d9200a3487",
            traits: []
        ),
        // Tokenizer (Apache 2.0), bridged into MLXLMCommon by MLXHuggingFace's macro.
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.4.0"),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        // Debug-only live layout tweaking (sibling checkout); compiled out of Release builds.
        .package(name: "Tweakbench", path: "../../Tweakbench"),
    ],
    targets: [
        // Apple Container sandboxes on the `container` CLI. No MLX, so its tests can run under
        // `swift test` (the GPU caveat below doesn't apply).
        .target(
            name: "MinionsContainer",
            dependencies: [
                .product(name: "MinionsCore", package: "Minions"),
                .product(name: "MinionsEngine", package: "Minions"),
            ],
            swiftSettings: swift6
        ),
        .testTarget(
            name: "MinionsContainerTests",
            dependencies: ["MinionsContainer"],
            swiftSettings: swift6
        ),
        // Web access on the host (ST-004): the filtering egress proxy (Network framework) and,
        // from p5-webkit, the WebKit fetcher. No MLX, so its tests run under `swift test`.
        .target(
            name: "MinionsWeb",
            dependencies: [
                .product(name: "MinionsCore", package: "Minions"),
                .product(name: "MinionsEngine", package: "Minions"),
            ],
            swiftSettings: swift6
        ),
        .testTarget(
            name: "MinionsWebTests",
            dependencies: ["MinionsWeb", .product(name: "MinionsStore", package: "Minions")],
            swiftSettings: swift6
        ),
        // The real backend: MLX language model, Apple Container sandbox, WebKit fetcher.
        .target(
            name: "MinionsMLX",
            dependencies: [
                "MinionsContainer",
                "MinionsWeb",
                .product(name: "MinionsCore", package: "Minions"),
                .product(name: "MinionsEngine", package: "Minions"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                // rt-006 (D-076): vision-capable models (Qwen3.5 keeps its vision tower).
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                // D-132: ForwardingLanguageModel, to adapt a library model to a new checkpoint.
                .product(name: "MLXScriptedLM", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ],
            swiftSettings: swift6
        ),
        // `minions-mlx` — smoke, and from Phase 1 ask / bench / serve. Embedded in the app.
        .executableTarget(
            name: "MinionsMLXCLI",
            dependencies: [
                "MinionsMLX",
                .product(name: "MinionsPresentation", package: "Minions"),
                .product(name: "MinionsStore", package: "Minions"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: swift6
        ),
        // The SwiftUI app. Injects the MLX backend when a model is installed, else StubBackend.
        .executableTarget(
            name: "MinionsApp",
            dependencies: [
                "MinionsMLX",
                "MinionsContainer",
                "MinionsWeb",
                .product(name: "MinionsCore", package: "Minions"),
                .product(name: "MinionsPresentation", package: "Minions"),
                .product(name: "MinionsEngine", package: "Minions"),
                .product(name: "MinionsStore", package: "Minions"),
                // tel-build (D-119): starts the recorder; empty in a normal build.
                .product(name: "MinionsTelemetry", package: "Minions"),
                .product(name: "Tweakbench", package: "Tweakbench"),
            ],
            swiftSettings: swift6 + telemetrySettings
        ),
        // Minions Log Reader (D-121, D-137): the MLX-free reader core plus in-process MLX models.
        .executableTarget(
            name: "MinionsLogReader",
            dependencies: [
                "MinionsMLX",
                .product(name: "MinionsCore", package: "Minions"),
                .product(name: "MinionsEngine", package: "Minions"),
                .product(name: "MinionsLogReaderCore", package: "Minions"),
            ],
            swiftSettings: swift6
        ),
        // NOTE: no test target for GPU code — the SwiftPM test runner can't load mlx-swift's
        // metallib. MLX numerics are verified by running minions-mlx (smoke, parity, bench).
    ]
)
