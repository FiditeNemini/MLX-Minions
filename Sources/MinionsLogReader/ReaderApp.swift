import AppKit
import MinionsDiagnosticsFormat
import MinionsLogReaderCore
import SwiftUI
import UniformTypeIdentifiers

// tel-reader (debug-telemetry spec §6, D-121): Minions Log Reader, a separate app that opens a
// debug bundle (.zip) by drop, File › Open or the Dock icon, checks it, and shows it page by page.
// It reads only the files it's given and never changes the bundle; its only network use is the
// diagnosing model you choose, on this Mac or the local network (D-128). Export
// Redacted Copy writes a new zip.

@main
struct MinionsLogReaderApp: App {
    @NSApplicationDelegateAdaptor(ReaderDelegate.self) private var delegate
    @State private var model = ReaderModel.shared
    @State private var diagnosis = DiagnosisModel.shared

    var body: some Scene {
        Window("Minions Log Reader", id: "reader") {
            ReaderView()
                .environment(model)
                .environment(diagnosis)
                .frame(minWidth: 1000, minHeight: 600)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Debug Bundle…") { model.chooseBundle() }
                    .keyboardShortcut("o")
                Button("Export Redacted Copy…") { model.exportRedacted() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(model.bundle == nil)
            }
            CommandGroup(after: .textEditing) {
                Button("Find") { model.focusSearch += 1 }
                    .keyboardShortcut("f")
            }
        }
    }
}

/// Opens bundles dropped on the Dock icon or opened from Finder.
final class ReaderDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        MainActor.assumeIsolated { ReaderModel.shared.open(urls) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { ReaderModel.shared.close() }
        LlamaServerLauncher.shared.stopNow()
    }
}

enum ReaderPage: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case report = "Report"
    case diagnose = "Diagnose"
    case timeline = "Timeline"
    case tasks = "Tasks & Runs"
    case tools = "Tool calls"
    case model = "Model"
    case transcripts = "Transcripts"
    case benchmarks = "Benchmarks"
    case sandbox = "Sandbox"
    case web = "Web"
    case messaging = "Messaging"
    case audit = "Audit"
    case system = "System & Settings"
    case pii = "PII scan"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .overview: "doc.text.magnifyingglass"
        case .report: "doc.richtext"
        case .diagnose: "stethoscope"
        case .timeline: "clock"
        case .tasks: "list.bullet.indent"
        case .tools: "wrench.and.screwdriver"
        case .model: "cpu"
        case .transcripts: "text.bubble"
        case .benchmarks: "gauge.with.dots.needle.67percent"
        case .sandbox: "shippingbox"
        case .web: "globe"
        case .messaging: "envelope"
        case .audit: "checkmark.seal"
        case .system: "gearshape"
        case .pii: "eye.trianglebadge.exclamationmark"
        }
    }

    /// The record category a plain record page shows.
    var category: TelemetryCategory? {
        switch self {
        case .model: .model
        case .benchmarks: .benchmarks
        case .sandbox: .sandbox
        case .web: .web
        case .messaging: .messaging
        default: nil
        }
    }
}

@MainActor @Observable
final class ReaderModel {
    static let shared = ReaderModel()

    var bundle: DebugBundleReader?
    /// D-130: a release build's Feedback report and/or audit export, opened instead of a bundle.
    var feedback: FeedbackEvidence?
    var index: BundleIndex?
    var audit: BundleAudit?
    var hits: [BundleHit] = []
    var error: String?
    var status: String?
    var opening = false
    var page: ReaderPage = .overview
    var search = ""
    var focusSearch = 0
    /// The `corr` whose chain the timeline highlights.
    var corr: String?
    /// The record the timeline scrolls to and selects (from a PII hit or a task).
    var jumpTo: String?

    let scanner = PIIScanner(
        context: PIIScanner.Context(
            homeDirectory: NSHomeDirectory(),
            userName: NSUserName(),
            hostNames: [Host.current().localizedName].compactMap { $0 }
        )
    )

    /// Something is open: a bundle or Feedback evidence.
    var isOpen: Bool { bundle != nil || feedback != nil }

    var title: String { bundle?.folder.lastPathComponent ?? feedback?.name ?? "Minions Log Reader" }

    /// The pages that apply to what is open: a bundle has them all but Report; Feedback
    /// evidence has its report, Diagnose and (with an audit export) Audit.
    var pages: [ReaderPage] {
        guard let feedback else { return ReaderPage.allCases.filter { $0 != .report } }
        return (feedback.report.isEmpty ? [] : [.report]) + [.diagnose]
            + (feedback.audit == nil ? [] : [.audit])
    }

    var integrityOK: Bool {
        bundle?.integrity.values.allSatisfy { $0 == .ok } ?? false
    }

    func chooseBundle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes =
            [.zip] + ["md", "markdown", "jsonl"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.message =
            "Choose a debug bundle (.zip), or a Feedback report (.md) with or without its audit export (.jsonl)"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        open(panel.urls)
    }

    /// A .zip opens as a debug bundle; otherwise the files are Feedback evidence (D-130).
    func open(_ urls: [URL]) {
        if let zip = urls.first(where: { $0.pathExtension.lowercased() == "zip" }) {
            open(zip)
            return
        }
        close()
        do {
            let evidence = try FeedbackEvidence.open(urls)
            feedback = evidence
            audit = evidence.audit
            page = evidence.report.isEmpty ? .audit : .report
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func open(_ url: URL) {
        close()
        opening = true
        status = "Opening \(url.lastPathComponent)…"
        let scanner = scanner
        Task.detached {
            let result = Result { try DebugBundleReader.open(url) }
            let prepared = (try? result.get()).map { reader in
                (
                    BundleIndex(records: reader.records), BundleAudit(reader.data("audit.jsonl")),
                    reader.scan(scanner)
                )
            }
            await MainActor.run {
                self.opening = false
                self.status = nil
                switch result {
                case .success(let reader):
                    self.bundle = reader
                    self.index = prepared?.0
                    self.audit = prepared?.1
                    self.hits = prepared?.2 ?? []
                    self.page = .overview
                case .failure(let error):
                    self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }
    }

    func close() {
        bundle?.discard()
        bundle = nil
        feedback = nil
        index = nil
        audit = nil
        hits = []
        error = nil
        corr = nil
        jumpTo = nil
    }

    func exportRedacted() {
        guard let bundle else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        panel.message = "Choose where to save the redacted copy"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        do {
            let zip = try bundle.exportRedacted(scanner, to: folder)
            status = "Saved \(zip.lastPathComponent)"
            NSWorkspace.shared.activateFileViewerSelecting([zip])
        } catch {
            self.error = "The redacted copy couldn't be saved: \(error.localizedDescription)"
        }
    }

    func show(_ record: BundleRecord) {
        jumpTo = record.id
        corr = record.envelope.corr
        page = .timeline
    }

    func record(file: String, line: Int) -> BundleRecord? {
        index?.records.first { $0.file == file && $0.line == line }
    }

    func matches(_ record: BundleRecord) -> Bool {
        guard !search.isEmpty else { return true }
        let e = record.envelope
        if e.event.localizedCaseInsensitiveContains(search)
            || e.cat.rawValue.localizedCaseInsensitiveContains(search)
        {
            return true
        }
        if e.corr?.localizedCaseInsensitiveContains(search) == true { return true }
        return e.data.values.contains { $0.text.localizedCaseInsensitiveContains(search) }
    }
}

extension TelemetryCategory {
    /// A system colour per category (no hard-coded values), so the timeline reads at a glance.
    var tint: Color {
        switch self {
        case .scheduler: .blue
        case .runs: .indigo
        case .tools: .orange
        case .model: .purple
        case .transcripts: .teal
        case .benchmarks: .green
        case .sandbox: .brown
        case .web: .cyan
        case .messaging: .pink
        case .audit: .mint
        default: .secondary
        }
    }
}

extension BundleRecord {
    /// The record as pretty JSON, for the detail pane and Copy as JSON.
    var prettyJSON: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(envelope)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    var time: String {
        // `2026-12-03T09:05:29.661+11:00` → `09:05:29.661`
        let parts = envelope.ts.split(separator: "T")
        guard parts.count == 2 else { return envelope.ts }
        return String(parts[1].prefix(12))
    }

    var summary: String {
        let skip: Set = [
            "args", "content", "system", "last", "text", "thinking", "stdout", "stderr", "calls",
        ]
        return envelope.data.sorted { $0.key < $1.key }
            .filter { !skip.contains($0.key) }
            .map { "\($0.key)=\($0.value.text.prefix(60))" }
            .joined(separator: "  ")
    }
}

func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

func plural(_ count: Int, _ noun: String) -> String {
    "\(count) \(noun)\(count == 1 ? "" : "s")"
}
