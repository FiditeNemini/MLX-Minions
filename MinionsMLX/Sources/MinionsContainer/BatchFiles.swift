import Foundation
import MinionsEngine

/// Moving many files through one `container exec` instead of one or two each (p4-gate: 300
/// files took about 37 s in and 19 s out). Two fixed Python scripts, passed as argv and never
/// through a shell, read a simple framing on stdin; paths are validated `SandboxPath`s on the way
/// in. What comes back out is the sandbox's output, so the decoder accepts exactly one record per
/// requested path and refuses anything else whole (the caller then reads file by file).
///
/// In: per file, `path NUL size NUL bytes`. Out: per requested path, in order, `D size NUL bytes`
/// (the data), `N NUL` (not found), `T NUL` (over the cap) or `E message NUL`.
enum BatchFiles {
    /// Most output one read exec may produce: what is held in memory at once.
    static let readBudget = 16 << 20
    /// Per-record framing allowance in that budget.
    static let recordOverhead = 32

    /// Writes the framed files under the working directory (the workspace), making folders.
    static let writeScript = """
        import os, sys
        data = sys.stdin.buffer.read()
        i = 0
        while i < len(data):
            j = data.index(b"\\0", i)
            k = data.index(b"\\0", j + 1)
            path = data[i:j].decode("utf-8")
            size = int(data[j + 1:k])
            body = data[k + 1:k + 1 + size]
            if len(body) != size or path.startswith("/") or ".." in path.split("/"):
                sys.exit("malformed batch")
            parent = os.path.dirname(path)
            if parent:
                os.makedirs(parent, exist_ok=True)
            with open(path, "wb") as f:
                f.write(body)
            i = k + 1 + size
        """

    /// Reads the NUL-separated paths on stdin (relative to the workspace), at most argv[1] bytes
    /// each. Opens without blocking and reads regular files only.
    static let readScript = """
        import os, stat, sys
        cap = int(sys.argv[1])
        out = sys.stdout.buffer
        def msg(e):
            return (e.strerror or "error").encode("utf-8", "replace")[:200].replace(b"\\0", b"")
        for raw in sys.stdin.buffer.read().split(b"\\0"):
            if not raw:
                continue
            try:
                fd = os.open(raw, os.O_RDONLY | os.O_NONBLOCK)
            except FileNotFoundError:
                out.write(b"N\\0")
                continue
            except OSError as e:
                out.write(b"E" + msg(e) + b"\\0")
                continue
            try:
                if not stat.S_ISREG(os.fstat(fd).st_mode):
                    out.write(b"Enot a regular file\\0")
                    continue
                chunks, n = [], 0
                while n <= cap:
                    b = os.read(fd, cap + 1 - n)
                    if not b:
                        break
                    chunks.append(b)
                    n += len(b)
                body = b"".join(chunks)
                if len(body) > cap:
                    out.write(b"T\\0")
                else:
                    out.write(b"D%d\\0" % len(body) + body)
            except OSError as e:
                out.write(b"E" + msg(e) + b"\\0")
            finally:
                os.close(fd)
        """

    static func writeFrames(_ files: [SandboxPath: Data]) -> Data {
        var out = Data()
        for path in files.keys.sorted(by: { $0.description < $1.description }) {
            guard let body = files[path] else { continue }
            out += Data(path.description.utf8)
            out.append(0)
            out += Data(String(body.count).utf8)
            out.append(0)
            out += body
        }
        return out
    }

    /// Files grouped so each group's bytes stay within `budget` (a file larger than it goes alone).
    static func chunks(_ files: [SandboxPath: Data], budget: Int) -> [[SandboxPath: Data]] {
        var groups: [[SandboxPath: Data]] = []
        var current: [SandboxPath: Data] = [:]
        var size = 0
        for path in files.keys.sorted(by: { $0.description < $1.description }) {
            guard let body = files[path] else { continue }
            if !current.isEmpty, size + body.count > budget {
                groups.append(current)
                current = [:]
                size = 0
            }
            current[path] = body
            size += body.count
        }
        if !current.isEmpty { groups.append(current) }
        return groups
    }

    static func readRequest(_ paths: [SandboxPath]) -> Data {
        Data(paths.map(\.description).joined(separator: "\u{0}").utf8)
    }

    /// How many files one read exec may cover so its output stays within `readBudget`.
    static func readChunkSize(cap: Int) -> Int {
        max(1, readBudget / (cap + recordOverhead))
    }

    /// One outcome per path, from the read script's output. Throws on anything malformed.
    static func decodeRead(
        _ data: Data,
        paths: [SandboxPath],
        cap: Int
    ) throws(SandboxError) -> [SandboxPath: Result<Data, SandboxError>] {
        let bytes = [UInt8](data)
        var i = 0
        var out: [SandboxPath: Result<Data, SandboxError>] = [:]
        func field() throws(SandboxError) -> ArraySlice<UInt8> {
            guard let end = bytes[i...].firstIndex(of: 0) else { throw malformed }
            defer { i = end + 1 }
            return bytes[i..<end]
        }
        for path in paths {
            guard i < bytes.count else { throw malformed }
            let tag = bytes[i]
            i += 1
            switch tag {
            case UInt8(ascii: "D"):
                let digits = try field()
                guard (1...12).contains(digits.count), digits.allSatisfy({ (48...57).contains($0) }),
                    let size = Int(String(decoding: digits, as: UTF8.self)), size <= cap,
                    bytes.count - i >= size
                else { throw malformed }
                out[path] = .success(Data(bytes[i..<(i + size)]))
                i += size
            case UInt8(ascii: "N"):
                guard try field().isEmpty else { throw malformed }
                out[path] = .failure(.fileNotFound(path.description))
            case UInt8(ascii: "T"):
                guard try field().isEmpty else { throw malformed }
                out[path] = .failure(.fileTooLarge(path: path.description, limit: cap))
            case UInt8(ascii: "E"):
                let message = SandboxOutput.message(Data(try field()), limit: 200)
                out[path] = .failure(.fileOperationFailed(message))
            default:
                throw malformed
            }
        }
        guard i == bytes.count else { throw malformed }
        return out
    }

    private static var malformed: SandboxError { .fileOperationFailed("unexpected output from the sandbox") }
}
