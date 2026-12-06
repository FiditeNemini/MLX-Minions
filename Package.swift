// swift-tools-version: 6.2
// Root package: MLX-free, container-free and WebKit-free, so it builds and tests in seconds.
// The MLX language model, the Apple Container sandbox, the WebKit fetcher, the minions-mlx CLI and
// the SwiftUI app live in the sibling MinionsMLX package (the composition root).
// See docs/dev/architecture.md.
import Foundation
import PackageDescription

let swift6: [SwiftSetting] = [.swiftLanguageMode(.v6)]

// Debug telemetry (debug-telemetry spec §3.2, D-116): compiled in only when the build is made with
// MINIONS_DEBUG_TELEMETRY=1 (and its own --scratch-path, since SwiftPM caches this manifest).
// Otherwise MinionsTelemetry is the empty shim alone and doesn't even link the format module.
let telemetry = ProcessInfo.processInfo.environment["MINIONS_DEBUG_TELEMETRY"] == "1"
let telemetrySettings: [SwiftSetting] = telemetry ? [.define("MINIONS_DEBUG_TELEMETRY")] : []

let package = Package(
    name: "Minions",
    // macOS 26: the team minimum Minions already ships with, and the floor for Apple's
    // Containerization framework (NOTES.md D-002).
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "MinionsCore", targets: ["MinionsCore"]),
        .library(name: "MinionsEngine", targets: ["MinionsEngine"]),
        .library(name: "MinionsStore", targets: ["MinionsStore"]),
        .library(name: "MinionsPresentation", targets: ["MinionsPresentation"]),
        .library(name: "MinionsDiagnosticsFormat", targets: ["MinionsDiagnosticsFormat"]),
        .library(name: "MinionsTelemetry", targets: ["MinionsTelemetry"]),
        .executable(name: "minions", targets: ["MinionsCLI"]),
        .executable(name: "MinionsLogReader", targets: ["MinionsLogReader"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        // SQLite persistence (MIT). Root package only, and only the MinionsStore target links it
        // (NOTES.md D-014).
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
    ],
    targets: [
        // Pure, Sendable domain types shared by every layer: agents, tasks, grants, chat and
        // tool calls, the content-free status envelope. No dependencies.
        .target(name: "MinionsCore", swiftSettings: swift6),

        // tel-format (D-115): the debug-telemetry record, bundle manifest and PII scanner, shared
        // by the app's telemetry build and the Log Reader so the schema can't drift. No
        // dependencies, and nothing here records anything: it is the format only.
        .target(name: "MinionsDiagnosticsFormat", swiftSettings: swift6),
        .testTarget(
            name: "MinionsDiagnosticsFormatTests",
            dependencies: ["MinionsDiagnosticsFormat"],
            swiftSettings: swift6
        ),

        // tel-reader (D-117, D-121): Minions Log Reader. The core (open, verify, records, PII scan,
        // redacted copy) is a library so it can be tested; the app is a thin SwiftUI shell. Neither
        // depends on the engine: a bundle is read as data only.
        .target(name: "MinionsLogReaderCore", dependencies: ["MinionsDiagnosticsFormat", "MinionsCore", "MinionsEngine"], swiftSettings: swift6),
        .testTarget(name: "MinionsLogReaderCoreTests", dependencies: ["MinionsLogReaderCore", "MinionsCore", "MinionsDiagnosticsFormat", "MinionsEngine"], swiftSettings: swift6),
        .executableTarget(name: "MinionsLogReader", dependencies: ["MinionsLogReaderCore", "MinionsEngine"], swiftSettings: swift6),

        // tel-recorder (D-116): `DebugTelemetry.record`, always compiled and empty in normal
        // builds; the recorder and its JSONL ring buffer exist only in a telemetry build.
        .target(
            name: "MinionsTelemetry",
            dependencies: telemetry ? ["MinionsDiagnosticsFormat"] : [],
            swiftSettings: swift6 + telemetrySettings
        ),
        .testTarget(
            name: "MinionsTelemetryTests",
            dependencies: ["MinionsTelemetry"] + (telemetry ? ["MinionsDiagnosticsFormat"] : []),
            swiftSettings: swift6 + telemetrySettings
        ),

        // The engine seam: capability protocols (LanguageModel, SandboxRuntime, WebFetching),
        // the EngineBackend aggregate, the MinionsEngine facade and the StubBackend.
        .target(
            name: "MinionsEngine",
            // tel-instrument (D-118): `DebugTelemetry.record` only; empty in a normal build.
            dependencies: ["MinionsCore", "MinionsTelemetry"],
            swiftSettings: swift6
        ),

        // Persistence behind the engine's store protocols: one SQLite database (GRDB) with the
        // audit chain and status outbox, artifact files named by SHA-256, Keychain credentials.
        .target(
            name: "MinionsStore",
            dependencies: [
                "MinionsCore",
                "MinionsEngine",
                // D-119: a telemetry build's own data folder and Keychain service.
                "MinionsTelemetry",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            swiftSettings: swift6 + telemetrySettings
        ),

        // The logic behind the app's screens (Phase 6, D-034): thread items, task-list filters,
        // the status-event reducer, theme data. No SwiftUI, no MLX, so it is tested here, fast.
        .target(
            name: "MinionsPresentation",
            dependencies: ["MinionsCore", "MinionsEngine"],
            swiftSettings: swift6
        ),
        .testTarget(
            name: "MinionsPresentationTests",
            dependencies: ["MinionsPresentation"],
            swiftSettings: swift6
        ),

        // `minions` — a thin command router over the engine (StubBackend). The MLX-linked
        // `minions-mlx` in MinionsMLX runs real inference, sandboxes and `serve`.
        .executableTarget(
            name: "MinionsCLI",
            dependencies: [
                "MinionsEngine",
                "MinionsStore",
                "MinionsPresentation",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: swift6
        ),
        // Engine tests may use MinionsStore's in-memory stores to drive the loop end to end.
        .testTarget(
            name: "MinionsEngineTests",
            // tel-instrument: in a telemetry build these tests also check what the engine records.
            dependencies: ["MinionsEngine", "MinionsStore", "MinionsTelemetry"]
                + (telemetry ? ["MinionsDiagnosticsFormat"] : []),
            swiftSettings: swift6 + telemetrySettings
        ),
        .testTarget(
            name: "MinionsStoreTests",
            dependencies: ["MinionsStore", .product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: swift6
        ),
    ]
)
