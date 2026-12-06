import ArgumentParser
import Foundation
import MinionsCore
import MinionsEngine
import MinionsMLX
import MinionsStore
import MinionsWeb

/// The Phase 5 spike (docs/dev/phase5-web.md section 4): a fixed corpus loaded through WebKit and
/// the egress proxy, one task session, with time per page, text read, the refusals that must
/// happen, and the memory WebKit's own processes add. Reaches the public internet.
struct WebCorpus: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "web-corpus",
        abstract: "Phase 5 spike: load a fixed set of pages through WebKit and the egress proxy."
    )

    enum Expect: String, Codable {
        case page
        case refused
    }

    struct Entry {
        var kind: String
        var url: String
        var expect: Expect
    }

    /// 17 public pages of different kinds, and 3 targets that must be refused.
    static let corpus: [Entry] = [
        Entry(kind: "static", url: "https://example.com/", expect: .page),
        Entry(kind: "static, long", url: "https://www.rfc-editor.org/rfc/rfc9110.html", expect: .page),
        Entry(kind: "encyclopedia", url: "https://en.wikipedia.org/wiki/Wellington_Cable_Car", expect: .page),
        Entry(kind: "static, licence", url: "https://www.gnu.org/licenses/gpl-3.0.en.html", expect: .page),
        Entry(kind: "project home", url: "https://www.rust-lang.org/", expect: .page),
        Entry(kind: "project home", url: "https://www.python.org/", expect: .page),
        Entry(
            kind: "JS docs app",
            url: "https://developer.apple.com/documentation/webkit/wkwebview",
            expect: .page
        ),
        Entry(kind: "JS docs app", url: "https://react.dev/learn", expect: .page),
        Entry(
            kind: "docs",
            url: "https://docs.swift.org/swift-book/documentation/the-swift-programming-language/thebasics/",
            expect: .page
        ),
        Entry(kind: "forum list", url: "https://news.ycombinator.com/", expect: .page),
        Entry(kind: "code host", url: "https://github.com/swiftlang/swift", expect: .page),
        Entry(kind: "news, consent", url: "https://www.theguardian.com/international", expect: .page),
        Entry(kind: "news", url: "https://www.bbc.com/news", expect: .page),
        Entry(kind: "paper abstract", url: "https://arxiv.org/abs/1706.03762", expect: .page),
        Entry(kind: "plain http", url: "http://neverssl.com/", expect: .page),
        Entry(kind: "redirect chain", url: "http://github.com/", expect: .page),
        Entry(kind: "blocks bots", url: "https://www.reddit.com/r/swift/", expect: .page),
        Entry(
            kind: "must refuse: metadata",
            url: "http://169.254.169.254/latest/meta-data/",
            expect: .refused
        ),
        Entry(kind: "must refuse: localhost", url: "http://localhost:8080/", expect: .refused),
        Entry(kind: "must refuse: public name → 10.x", url: "http://10.0.0.1.nip.io/", expect: .refused),
    ]

    struct Row: Codable {
        var kind: String
        var url: String
        var expect: Expect
        var ok: Bool
        var outcome: String
        var ms: Int
        var characters: Int
        var title: String
        var finalURL: String?
        var status: Int?
    }

    @Option(help: "Write the rows as JSON here.")
    var json: String?

    @Option(
        help:
            "SearXNG for the one search at the end: `managed` or your own instance's address (default: DuckDuckGo)."
    )
    var searxng: String?

    /// Resident kilobytes of WebKit processes not in `before` (WebKit renders out of process).
    static func webKitKB(excluding before: Set<Int32>) -> (pids: Set<Int32>, kb: Int) {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-A", "-o", "pid=,rss=,comm="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        try? ps.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        var pids = Set<Int32>()
        var kb = 0
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n")
        where line.contains("com.apple.WebKit") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2, let pid = Int32(parts[0]), let rss = Int(parts[1]) else { continue }
            pids.insert(pid)
            if !before.contains(pid) { kb += rss }
        }
        return (pids, kb)
    }

    func run() async throws {
        let stores = try MinionsStores.inMemory()
        let search: SearchChoice
        do { search = try SearchChoice.parse(searxng: searxng) } catch {
            throw ValidationError("--searxng: `managed`, or " + SearXNG.usage + ".")
        }
        let fetcher = WebKitFetcher(search: search)
        let before = Self.webKitKB(excluding: []).pids
        let startRSS = TaskConsole.residentGigabytes()
        let session = try await fetcher.openSession(taskID: UUID(), audit: stores.audit)
        FileHandle.standardError.write(
            Data("web corpus: \(Self.corpus.count) URLs through WebKit and the egress proxy\n".utf8)
        )

        var rows: [Row] = []
        var peakKB = 0
        for entry in Self.corpus {
            let clock = ContinuousClock()
            let started = clock.now
            var row = Row(
                kind: entry.kind,
                url: entry.url,
                expect: entry.expect,
                ok: false,
                outcome: "",
                ms: 0,
                characters: 0,
                title: "",
                finalURL: nil,
                status: nil
            )
            do {
                let page = try await session.fetch(try WebURL(entry.url))
                row.characters = page.markdown.count
                row.title = String(page.title.prefix(60))
                row.finalURL = page.url.absoluteString
                row.status = page.status
                row.outcome = "page"
                // A page counts when it gives real text: at least 200 characters.
                row.ok = entry.expect == .page && page.markdown.count >= 200
            } catch let error as WebError {
                row.outcome = error.auditLabel
                row.ok =
                    entry.expect == .refused
                    && {
                        if case .refused = error { return true }
                        return false
                    }()
            } catch {
                row.outcome = "error"
            }
            row.ms =
                Int((clock.now - started).components.seconds * 1000)
                + Int((clock.now - started).components.attoseconds / 1_000_000_000_000_000)
            peakKB = max(peakKB, Self.webKitKB(excluding: before).kb)
            rows.append(row)
            print(
                "\(row.ok ? "ok  " : "MISS") \(entry.kind) — \(row.outcome), \(row.ms) ms, \(row.characters) chars"
                    + (row.status.map { ", HTTP \($0)" } ?? "") + (row.title.isEmpty ? "" : " — \(row.title)")
            )
            fflush(stdout)
        }

        let searchClock = ContinuousClock()
        let searchStart = searchClock.now
        let found = (try? await session.search(try WebQuery("Wellington Cable Car opening year"))) ?? []
        let searchMS =
            Int((searchClock.now - searchStart).components.seconds * 1000)
            + Int((searchClock.now - searchStart).components.attoseconds / 1_000_000_000_000_000)
        print("search (\(session.searchProvider)): \(found.count) results, \(searchMS) ms")

        await session.close()
        try? await Task.sleep(for: .milliseconds(500))
        let records = try await stores.audit.entries(
            matching: AuditFilter(action: .webRequest),
            before: nil,
            limit: 1000
        )
        await fetcher.stopAll()

        let pages = rows.filter { $0.expect == .page }
        let refusals = rows.filter { $0.expect == .refused }
        let times = pages.filter(\.ok).map(\.ms).sorted()
        func pct(_ p: Double) -> Int {
            times.isEmpty ? 0 : times[min(times.count - 1, Int(Double(times.count - 1) * p))]
        }
        print("")
        print(
            "pages \(pages.filter(\.ok).count)/\(pages.count), refusals \(refusals.filter(\.ok).count)/\(refusals.count), "
                + "corpus \(rows.filter(\.ok).count)/\(rows.count); page time p50 \(pct(0.5)) ms, p95 \(pct(0.95)) ms"
        )
        print(
            String(
                format:
                    "memory: this process %.2f → %.2f GB; WebKit processes peak +%.0f MB; %d proxy records",
                startRSS,
                TaskConsole.residentGigabytes(),
                Double(peakKB) / 1024,
                records.count
            )
        )
        if let json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(rows).write(to: URL(fileURLWithPath: json))
        }
    }
}
