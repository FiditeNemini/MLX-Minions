import Darwin
import Foundation

// RT-012: path confinement for the read-only workspace tools. The model's `path` is hostile input:
// it is validated lexically, resolved through symlinks on both the root and the target, and then
// required to sit under the root by path component. Nothing here writes, creates or deletes.

enum WorkspaceSandbox {
    /// A path that passed every check. `path` is absolute and only ever used to open the file;
    /// anything shown to the model comes from `relative`.
    struct Resolved {
        var root: String
        var path: String
        var relative: [String]

        var display: String { relative.isEmpty ? "." : relative.joined(separator: "/") }
    }

    static let noWorkspace: PathRefusal = "This task has no workspace folder."

    /// Names Minions' read-only tools never show or read: hidden entries, dependency and build
    /// output, private key files.
    static func isExcluded(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower.hasPrefix(".") && lower != "." && lower != ".." { return true }
        if lower.hasSuffix(".pem") || lower.hasSuffix(".key") { return true }
        return ["node_modules", "target", "build", "build.noindex", "deriveddata", "dist"].contains(lower)
    }

    static let excludedMessage: PathRefusal =
        "Hidden paths, dependency and build directories, and private key files are not available."

    static func realpath(_ path: String) -> String? {
        guard let raw = Darwin.realpath(path, nil) else { return nil }
        defer { free(raw) }
        return String(cString: raw)
    }

    /// A small model now and then wraps a path, or a whole command, in one extra pair of quotes
    /// (`"calc.py"`). Taken literally that names a file called `"calc.py"`, or asks the shell for
    /// a program called `python3 test.py`. This takes off exactly one pair of matching quotes
    /// around the whole value, and only when no quote of that kind is inside, so quoting that
    /// means something (`"my prog" --flag`, `"a" "b"`) is left alone.
    static func unquoted(_ value: String) -> String {
        guard value.count >= 3, let first = value.first, first == "\"" || first == "'",
            value.last == first
        else { return value }
        let inner = value.dropFirst().dropLast()
        return inner.contains(first) ? value : String(inner)
    }

    static func components(of path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    /// Resolves `raw` (nil means the workspace root) to a confined, existing path.
    static func resolve(_ raw: String?, in workspace: URL?) -> Result<Resolved, PathRefusal> {
        guard let workspace else { return .failure(noWorkspace) }
        guard let realRoot = realpath(workspace.path) else {
            return .failure("The workspace folder is not available.")
        }
        var wanted: [String] = []
        if let raw = raw.map(unquoted) {
            if raw.isEmpty { return .failure("The path must not be empty.") }
            if raw.contains("\0") { return .failure("The path contains an invalid character.") }
            if raw.hasPrefix("/") { return .failure("Use a path relative to the workspace folder.") }
            if raw.hasPrefix("~") { return .failure("Use a path relative to the workspace folder.") }
            for part in raw.split(separator: "/", omittingEmptySubsequences: true) {
                if part == ".." { return .failure("The path must not contain '..'.") }
                if part == "." { continue }
                if isExcluded(String(part)) { return .failure(excludedMessage) }
                wanted.append(String(part))
            }
        }
        let shown = wanted.isEmpty ? "." : wanted.joined(separator: "/")
        let candidate = wanted.isEmpty ? realRoot : realRoot + "/" + shown
        guard let target = realpath(candidate) else {
            return .failure("No such file or folder: \(shown).")
        }
        let rootParts = components(of: realRoot)
        let targetParts = components(of: target)
        guard targetParts.count >= rootParts.count, Array(targetParts.prefix(rootParts.count)) == rootParts
        else { return .failure("The path leaves the workspace folder.") }
        let relative = Array(targetParts.dropFirst(rootParts.count))
        if relative.contains(where: isExcluded) { return .failure(excludedMessage) }
        return .success(Resolved(root: realRoot, path: target, relative: relative))
    }

    /// Opens a regular file for a bounded read. Refuses symlinks at the final component,
    /// directories, devices, FIFOs and sockets, and never blocks on a FIFO.
    static func openRegular(_ path: String) -> Result<(handle: FileHandle, size: UInt64), PathRefusal> {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return .failure("The file could not be opened.") }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            return .failure("The file could not be inspected.")
        }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG else {
            close(fd)
            return .failure(
                kind == S_IFDIR
                    ? "That path is a folder; use list_files." : "Only regular files can be read."
            )
        }
        return .success((FileHandle(fileDescriptor: fd, closeOnDealloc: true), UInt64(info.st_size)))
    }

    /// Reads up to `count` bytes at `offset`.
    static func read(_ handle: FileHandle, offset: UInt64, count: Int) -> Data? {
        do {
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: count) ?? Data()
        } catch {
            return nil
        }
    }

    /// Decodes a slice of a file as UTF-8, tolerating a slice that starts or ends mid-character.
    /// Returns nil for binary content (NUL bytes or invalid UTF-8). `skipped` is how many bytes
    /// were dropped at the front; `used` is the end of the decoded text within the slice.
    static func decodeUTF8(_ data: Data, trimStart: Bool, trimEnd: Bool)
        -> (text: String, skipped: Int, used: Int)?
    {
        if data.contains(0) { return nil }
        let bytes = [UInt8](data)
        var start = 0
        if trimStart {
            while start < 3, start < bytes.count, bytes[start] & 0xC0 == 0x80 { start += 1 }
        }
        var end = bytes.count
        for _ in 0...(trimEnd ? 3 : 0) where end >= start {
            if let text = String(bytes: bytes[start..<end], encoding: .utf8) { return (text, start, end) }
            end -= 1
        }
        return nil
    }

    /// Strictly decodes the arguments: a JSON object with only `allowed` keys, of the right types.
    static func decode<T: Decodable>(_ type: T.Type, from json: String, allowed: Set<String>, usage: String)
        -> Result<T, PathRefusal>
    {
        let data = Data(json.utf8)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure("The arguments must be a JSON object. \(usage)")
        }
        if let extra = object.keys.sorted().first(where: { !allowed.contains($0) }) {
            return .failure("Unknown argument '\(extra.prefix(40))'. \(usage)")
        }
        guard let value = try? JSONDecoder().decode(type, from: data) else {
            return .failure("The arguments are missing or have the wrong type. \(usage)")
        }
        return .success(value)
    }
}

/// Why a workspace path or argument was refused. Text only ever names the workspace-relative
/// path, never a host path.
struct PathRefusal: Error, ExpressibleByStringInterpolation {
    var text: String
    init(stringLiteral value: String) { text = value }
    init(stringInterpolation: DefaultStringInterpolation) {
        text = String(stringInterpolation: stringInterpolation)
    }
}
