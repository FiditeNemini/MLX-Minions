import Foundation
import MinionsCore

/// Toolsets ▸ Sandbox (UAT 24 Nov): what the sandbox image holds — its system, the programs
/// `run_command` can use with their versions, and every installed package. Taken by one fixed,
/// read-only script in a throwaway sandbox made exactly like a task's (offline, read-only root,
/// no host mounts, non-root), which is always destroyed afterwards. The output is untrusted text:
/// parsed line by line, cleaned and bounded.
public struct SandboxInventory: Sendable, Equatable {
    public struct Item: Sendable, Equatable, Identifiable {
        public var name: String
        public var version: String
        public var id: String { name }
    }

    public var system: String?
    public var programs: [Item]
    public var packages: [Item]

    public static let maxPackages = 2000
    public static let maxField = 120
    /// Programs asked for their version (the image's own `npm` may differ from its package).
    public static let programNames = ["python3", "node", "npm", "git", "pip3", "curl"]

    /// Reads only: the OS name, the apk package database, and each program's `--version`.
    public static let script = """
        . /etc/os-release 2>/dev/null; echo "@os ${PRETTY_NAME:-}"
        awk -F: '/^P:/{p=$2} /^V:/{print "@pkg " p " " $2}' /lib/apk/db/installed 2>/dev/null
        for c in \(programNames.joined(separator: " ")); do
          if command -v "$c" >/dev/null 2>&1; then printf '@prog %s ' "$c"; "$c" --version 2>&1 | head -n 1; fi
        done
        """

    public struct Problem: Error, Equatable, LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    /// Makes a throwaway sandbox, runs `script`, destroys the sandbox (also on failure).
    public static func take(runtime: any SandboxRuntime) async throws -> SandboxInventory {
        let sandbox = try await runtime.create(taskID: UUID(), image: nil)
        do {
            let result = try await sandbox.run(
                SandboxCommand(argv: ["/bin/sh", "-c", script], timeout: .seconds(60), outputCap: 512 * 1024)
            )
            try? await sandbox.destroy()
            guard result.exitCode == 0, !result.timedOut else {
                let why = result.timedOut ? "it timed out" : SandboxOutput.message(Data(result.stderr.utf8))
                throw Problem(message: "The sandbox image couldn't be read: \(why)")
            }
            return parse(result.stdout)
        } catch {
            try? await sandbox.destroy()
            throw error
        }
    }

    public static func parse(_ text: String) -> SandboxInventory {
        var system: String?
        var programs: [String: String] = [:]
        var packages: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = clean(String(raw))
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(
                String.init
            )
            guard let tag = parts.first else { continue }
            switch tag {
            case "@os":
                let value = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { system = String(value.prefix(maxField)) }
            case "@pkg" where parts.count == 3 && packages.count < maxPackages:
                packages[String(parts[1].prefix(maxField))] = String(parts[2].prefix(maxField))
            case "@prog" where parts.count == 3 && programNames.contains(parts[1]):
                programs[parts[1]] = version(in: parts[2])
            default:
                continue
            }
        }
        func items(_ map: [String: String]) -> [Item] {
            map.map { Item(name: $0.key, version: $0.value) }.sorted { $0.name < $1.name }
        }
        return SandboxInventory(system: system, programs: items(programs), packages: items(packages))
    }

    /// "Python 3.14.10" → "3.14.10", "v24.22.3" → "24.22.3", "git version 2.54.1" → "2.54.1".
    static func version(in text: String) -> String {
        let words = text.split(separator: " ")
        if let numeric = words.first(where: {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "v")).first?.isNumber == true
        }) {
            return String(numeric.drop { $0 == "v" }.prefix(maxField))
        }
        return String(text.prefix(maxField))
    }

    /// Printable characters only (no escape sequences), one line.
    static func clean(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }))
            .trimmingCharacters(in: .whitespaces)
    }
}
