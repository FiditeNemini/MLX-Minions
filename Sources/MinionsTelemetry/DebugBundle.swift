#if MINIONS_DEBUG_TELEMETRY
    import Foundation
    import MinionsDiagnosticsFormat

    /// tel-bundle (spec §5): builds the bundle folder in a temp directory, then lets the system zip
    /// it (`NSFileCoordinator` `.forUploading`, no zip dependency) and copies the zip out.
    enum DebugBundle {
        static let readme = """
            MLX-Minions debug bundle

            This bundle is NOT redacted. It contains the prompts, model replies and thinking, tool
            arguments and results, file paths and command output that a debug telemetry build
            recorded on this Mac. Open it in Minions Log Reader and use Export Redacted Copy before
            sharing it with anyone.

            manifest.json   build, Mac, launches, time range, and every file's size, SHA-256 and records
            <launch id>/    one folder per launch: JSONL per category, transcripts/<task>.jsonl
            other files     what the app added (system.json, settings.json, audit.jsonl, feedback.md)
            """

        static func make(
            telemetryRoot: URL,
            extras: [String: Data],
            info: DebugBundleInfo,
            destination: URL,
            now: Date = Date()
        ) throws -> URL {
            let fm = FileManager.default
            let name = "MLX-Minions-debug-\(stamp(now))-\(safe(info.build))"
            let work = fm.temporaryDirectory.appendingPathComponent("minions-bundle-\(UUID().uuidString)")
            let folder = work.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(
                at: folder,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            defer { try? fm.removeItem(at: work) }

            var files: [BundleManifest.FileEntry] = []
            var first: String?
            var last: String?
            func add(_ path: String, _ data: Data) throws {
                let url = folder.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
                files.append(BundleManifest.entry(path: path, contents: data))
            }

            let launches = ((try? fm.contentsOfDirectory(atPath: telemetryRoot.path)) ?? [])
                .filter { !$0.hasPrefix(".") && isFolder(telemetryRoot.appendingPathComponent($0)) }
                .sorted()
            for launch in launches {
                let launchURL = telemetryRoot.appendingPathComponent(launch, isDirectory: true)
                let walker = fm.enumerator(at: launchURL, includingPropertiesForKeys: [.isRegularFileKey])
                while let url = walker?.nextObject() as? URL {
                    guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                        continue
                    }
                    let relative = String(
                        url.standardizedFileURL.path.dropFirst(launchURL.standardizedFileURL.path.count + 1)
                    )
                    let path = launch + "/" + relative
                    guard BundlePath.isSafe(path), let data = try? Data(contentsOf: url) else { continue }
                    try add(path, data)
                    for ts in timestamps(data) {
                        if first.map({ ts < $0 }) ?? true { first = ts }
                        if last.map({ ts > $0 }) ?? true { last = ts }
                    }
                }
            }
            for (path, data) in extras.sorted(by: { $0.key < $1.key }) where BundlePath.isSafe(path) {
                try add(path, data)
            }
            try add("README.txt", Data(readme.utf8))

            let manifest = BundleManifest(
                app: .init(
                    version: info.version,
                    build: info.build,
                    gitSHA: info.gitSHA,
                    configuration: "DebugTelemetry"
                ),
                system: .init(macOS: info.macOS, chip: info.chip),
                launches: launches,
                timeRange: .init(start: first ?? "", end: last ?? ""),
                files: files.sorted { $0.path < $1.path }
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(manifest).write(to: folder.appendingPathComponent("manifest.json"))

            let target = destination.appendingPathComponent(name + ".zip")
            var coordinationError: NSError?
            var copyError: (any Error)?
            NSFileCoordinator().coordinate(
                readingItemAt: folder,
                options: .forUploading,
                error: &coordinationError
            ) {
                zipped in
                do {
                    try? fm.removeItem(at: target)
                    try fm.copyItem(at: zipped, to: target)
                    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                } catch {
                    copyError = error
                }
            }
            if let coordinationError { throw coordinationError }
            if let copyError { throw copyError }
            return target
        }

        /// The first and last record's `ts` of a JSONL file (records are written in order).
        private static func timestamps(_ data: Data) -> [String] {
            let lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
            return [lines.first, lines.last].compactMap { line in
                guard let line,
                    let envelope = try? TelemetryEnvelope(jsonLine: String(decoding: line, as: UTF8.self))
                else { return nil }
                return envelope.ts
            }
        }

        private static func isFolder(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }

        private static func stamp(_ date: Date) -> String {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyyMMdd-HHmmss"
            return f.string(from: date)
        }

        private static func safe(_ text: String) -> String {
            String(
                text.unicodeScalars.filter {
                    CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-"
                }
            )
        }
    }
#endif
