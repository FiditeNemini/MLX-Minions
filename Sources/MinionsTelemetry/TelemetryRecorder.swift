#if MINIONS_DEBUG_TELEMETRY
    import Foundation
    import MinionsDiagnosticsFormat
    import Synchronization

    /// The release check looks for this symbol (spec §9): it exists only in a telemetry build.
    @_cdecl("__minions_debug_telemetry_present")
    public func minionsDebugTelemetryPresent() -> Int32 { 1 }

    /// Writes telemetry records as JSONL, one file per category under `<root>/<launch id>/`
    /// (spec §4). `record` only buffers, under a lock, so records keep the order they were made in;
    /// `flush` appends the buffer to the files (the app calls it every second and on quit). Each
    /// file is a ring buffer: past half of `maxFileBytes` it becomes `<name>.1`, replacing the
    /// previous one, so a category holds at most about `maxFileBytes`. Only the newest
    /// `keepLaunches` launch folders are kept.
    public final class TelemetryRecorder: Sendable {
        /// The recorder `DebugTelemetry` writes to; the app sets it at launch.
        public static var current: TelemetryRecorder? {
            get { shared.withLock { $0 } }
            set { shared.withLock { $0 = newValue } }
        }
        private static let shared = Mutex<TelemetryRecorder?>(nil)

        /// Spec §10: 10 launches; 50 MB a file (a few GB at most on the 128 GB and 192 GB Macs).
        public static let defaultKeepLaunches = 10
        public static let defaultMaxFileBytes = 50 * 1024 * 1024

        /// Local time with milliseconds and offset: `2026-12-03T09:05:29.661+11:00` (spec §4).
        private static let timestamp = Date.ISO8601FormatStyle(
            includingFractionalSeconds: true,
            timeZone: .current
        )

        public let launchFolder: URL
        public let maxFileBytes: Int
        private let clockStart = ContinuousClock.now
        private let state = Mutex(State())

        private struct State {
            var pending: [(path: String, line: String)] = []
            var dropped = 0
        }

        /// Records that could not be written (unknown category or an encoding failure).
        public var dropped: Int { state.withLock { $0.dropped } }

        public init(
            root: URL,
            launchID: String,
            maxFileBytes: Int = defaultMaxFileBytes,
            keepLaunches: Int = defaultKeepLaunches
        ) {
            self.launchFolder = root.appendingPathComponent(launchID, isDirectory: true)
            self.maxFileBytes = max(1_024, maxFileBytes)
            let fm = FileManager.default
            // Records hold prompts and tool data: private to the user (0700 folders, 0600 files).
            try? fm.createDirectory(
                at: launchFolder,
                withIntermediateDirectories: true,
                attributes: Self.folderMode
            )
            try? fm.setAttributes(Self.folderMode, ofItemAtPath: root.path)
            try? fm.setAttributes(Self.folderMode, ofItemAtPath: launchFolder.path)
            Self.prune(root: root, keep: max(1, keepLaunches))
        }

        /// A launch id that sorts by time: `yyyyMMdd-HHmmss-<4 hex>`.
        public static func newLaunchID(now: Date = Date()) -> String {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
            let stamp = String(
                format: "%04d%02d%02d-%02d%02d%02d",
                c.year ?? 0,
                c.month ?? 0,
                c.day ?? 0,
                c.hour ?? 0,
                c.minute ?? 0,
                c.second ?? 0
            )
            return stamp + "-" + String(UUID().uuidString.prefix(4)).lowercased()
        }

        public func record(_ event: TelemetryEvent) {
            let since = (ContinuousClock.now - clockStart).components
            let mono =
                UInt64(max(0, since.seconds)) * 1_000_000_000
                + UInt64(max(0, since.attoseconds) / 1_000_000_000)
            guard let category = TelemetryCategory(rawValue: event.category) else {
                state.withLock { $0.dropped += 1 }
                return
            }
            let envelope = TelemetryEnvelope(
                ts: Date().formatted(Self.timestamp),
                mono: mono,
                cat: category,
                event: event.name,
                task: event.task,
                run: event.run,
                agent: event.agent,
                corr: event.corr,
                data: event.fields.mapValues(Self.value)
            )
            let path = category.fileName(task: event.task)
            state.withLock { s in
                guard let line = try? envelope.jsonLine() else {
                    s.dropped += 1
                    return
                }
                s.pending.append((path, line))
            }
        }

        /// Appends everything buffered to the files. Safe to call often and from anywhere.
        public func flush() {
            // The lock is held while writing, so two flushes never interleave a file's lines.
            state.withLock { s in
                guard !s.pending.isEmpty else { return }
                var byFile: [String: String] = [:]
                var order: [String] = []
                for item in s.pending {
                    if byFile[item.path] == nil { order.append(item.path) }
                    byFile[item.path, default: ""] += item.line + "\n"
                }
                s.pending.removeAll(keepingCapacity: true)
                for path in order {
                    if !append(Data(byFile[path, default: ""].utf8), to: path) { s.dropped += 1 }
                }
            }
        }

        private func append(_ data: Data, to path: String) -> Bool {
            let fm = FileManager.default
            let url = launchFolder.appendingPathComponent(path)
            try? fm.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: Self.folderMode
            )
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            if size > 0, size + data.count > maxFileBytes / 2 {
                let rolled = URL(fileURLWithPath: url.path + ".1")
                try? fm.removeItem(at: rolled)
                try? fm.moveItem(at: url, to: rolled)
            }
            guard
                fm.fileExists(atPath: url.path)
                    || fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                let handle = try? FileHandle(forWritingTo: url)
            else { return false }
            defer { try? handle.close() }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                return true
            } catch {
                return false
            }
        }

        private static var folderMode: [FileAttributeKey: Any] { [.posixPermissions: 0o700] }

        private static func value(_ field: TelemetryEvent.Field) -> DiagnosticValue {
            switch field {
            case .string(let s): .string(s)
            case .int(let i): .int(i)
            case .double(let d): .double(d)
            case .bool(let b): .bool(b)
            }
        }

        /// Removes launch folders beyond the newest `keep` (names sort by time). Only folders:
        /// anything else in the root is left alone.
        private static func prune(root: URL, keep: Int) {
            let fm = FileManager.default
            guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return }
            let launches = names.filter { name in
                var isDir: ObjCBool = false
                return !name.hasPrefix(".")
                    && fm.fileExists(atPath: root.appendingPathComponent(name).path, isDirectory: &isDir)
                    && isDir.boolValue
            }.sorted()
            for name in launches.dropLast(keep) {
                try? fm.removeItem(at: root.appendingPathComponent(name))
            }
        }
    }
#endif
