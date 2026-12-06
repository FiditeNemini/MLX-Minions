import Foundation

/// One telemetry event as call sites build it (debug-telemetry spec §3.3). The recorder turns it
/// into a JSONL record with a timestamp and a monotonic clock reading. In a normal build no event
/// is ever built: `DebugTelemetry.record` takes it as an autoclosure and never calls it.
public struct TelemetryEvent: Sendable {
    /// A category's raw name (`scheduler`, `runs`, `tools`, …). Kept as text so this file names no
    /// telemetry file in a normal build.
    public var category: String
    public var name: String
    public var task: UUID?
    public var run: UUID?
    public var agent: UUID?
    public var corr: String?
    public var fields: [String: Field]

    public enum Field: Sendable, Equatable {
        case string(String)
        case int(Int64)
        case double(Double)
        case bool(Bool)
    }

    public init(
        _ category: String,
        _ name: String,
        task: UUID? = nil,
        run: UUID? = nil,
        agent: UUID? = nil,
        corr: String? = nil,
        fields: [String: Field] = [:]
    ) {
        self.category = category
        self.name = name
        self.task = task
        self.run = run
        self.agent = agent
        self.corr = corr
        self.fields = fields
    }
}

/// The one telemetry API call sites use. Always compiled, so they need no `#if`; in a normal build
/// its bodies are empty and the event is never built (spec §2: absent rather than disabled).
public enum DebugTelemetry {
    /// True only in a build made with `MINIONS_DEBUG_TELEMETRY=1`.
    public static var isCompiledIn: Bool {
        #if MINIONS_DEBUG_TELEMETRY
            true
        #else
            false
        #endif
    }

    @inline(__always)
    public static func record(_ event: @autoclosure () -> TelemetryEvent) {
        #if MINIONS_DEBUG_TELEMETRY
            TelemetryRecorder.current?.record(event())
        #endif
    }

    /// tel-build: makes the shared recorder in a new launch folder under `root` and returns that
    /// folder. The app calls it once at launch. A no-op returning nil in a normal build, so the
    /// app needs no `#if`.
    @discardableResult
    public static func start(root: URL) -> URL? {
        #if MINIONS_DEBUG_TELEMETRY
            let recorder = TelemetryRecorder(root: root, launchID: TelemetryRecorder.newLaunchID())
            TelemetryRecorder.current = recorder
            return recorder.launchFolder
        #else
            return nil
        #endif
    }

    /// tel-bundle (spec §5): flushes, then zips every kept launch under `telemetryRoot` with
    /// `extras` (path → contents, e.g. `system.json`), a README and a manifest into
    /// `destination/MLX-Minions-debug-<stamp>-<build>.zip`, and returns the zip. Unsafe extra paths
    /// are left out. Nil in a normal build, which has nothing to bundle.
    public static func exportBundle(
        telemetryRoot: URL,
        extras: [String: Data],
        info: DebugBundleInfo,
        destination: URL
    ) throws -> URL? {
        #if MINIONS_DEBUG_TELEMETRY
            flush()
            return try DebugBundle.make(
                telemetryRoot: telemetryRoot,
                extras: extras,
                info: info,
                destination: destination
            )
        #else
            return nil
        #endif
    }

    /// Writes buffered records now (on quit, before a bundle). A no-op in a normal build.
    @inline(__always)
    public static func flush() {
        #if MINIONS_DEBUG_TELEMETRY
            TelemetryRecorder.current?.flush()
        #endif
    }
}

/// What a debug bundle's manifest says about the build and the Mac (spec §5).
public struct DebugBundleInfo: Sendable {
    public var version: String
    public var build: String
    public var gitSHA: String
    public var macOS: String
    public var chip: String

    public init(version: String, build: String, gitSHA: String, macOS: String, chip: String) {
        self.version = version
        self.build = build
        self.gitSHA = gitSHA
        self.macOS = macOS
        self.chip = chip
    }
}
