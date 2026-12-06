import AppKit
import MinionsEngine
import MinionsLogReaderCore
import MinionsMLX
import SwiftUI
import UniformTypeIdentifiers

/// D-128: the model the reader diagnoses with, the source snapshot it reads, and the investigation.
@MainActor @Observable
final class DiagnosisModel {
    static let shared = DiagnosisModel()

    struct Step: Identifiable {
        let id = UUID()
        var title: String
        var detail: String
        var symbol: String
    }

    private static let selectedKey = "diagnosis.model"
    private static let sourceKey = "diagnosis.sourceFolder"
    private static let addressesKey = "diagnosis.addresses"

    var choices: [DiagnosisModelChoice] = []
    var selected: DiagnosisModelChoice? {
        didSet {
            if let selected, let data = try? JSONEncoder().encode(selected) {
                UserDefaults.standard.set(data, forKey: Self.selectedKey)
            }
        }
    }
    var refreshing = false
    var library: SourceLibrary?
    var libraryNote = "Loading the source snapshot…"

    var question = Diagnosis.defaultQuestion
    var steps: [Step] = []
    var notes = ""
    /// The model's reasoning as it streams (the last ~24k characters), and its current turn.
    var thinking = ""
    var turn = 0
    /// Expanded step rows, kept here so streaming updates don't collapse them.
    var expanded: Set<UUID> = []
    var report = ""
    var error: String?
    var running = false
    private var job: Task<Void, Never>?
    /// D-137: the MLX model loaded in this process, kept between diagnoses (one at a time).
    private var local: (folder: String, model: MLXChatModel)?

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.selectedKey) {
            selected = try? JSONDecoder().decode(DiagnosisModelChoice.self, from: data)
        }
        loadLibrary(UserDefaults.standard.url(forKey: Self.sourceKey))
        Task { await refresh() }
    }

    var addresses: [String] { UserDefaults.standard.stringArray(forKey: Self.addressesKey) ?? [] }

    func refresh() async {
        refreshing = true
        let installed = DiagnosisModels.installed(in: DiagnosisModels.modelsRoot())
        let found = await DiagnosisModels.discover(extra: addresses)
        choices = installed.mlx + installed.engines + found
        // First run: the team's best installed model (Qwen4, then Inkling 2). Never replaces a choice.
        if selected == nil { selected = installed.mlx.first }
        // Keep the user's choice listed even when its server is off; never switch silently.
        if let selected, !choices.contains(selected) { choices.append(selected) }
        refreshing = false
    }

    func addAddress(_ text: String) -> String? {
        guard let url = EndpointAddress.normalize(text), let host = url.host() else {
            return "Only this Mac or your local network, for example 192.168.1.20:8000."
        }
        let address = host + (url.port.map { ":\($0)" } ?? "")
        UserDefaults.standard.set(Array(Set(addresses + [address])).sorted(), forKey: Self.addressesKey)
        Task { await refresh() }
        return nil
    }

    // MARK: Source

    /// The folder chosen with Use Source Folder…, else the snapshot inside the app.
    func loadLibrary(_ chosen: URL?) {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("Source", isDirectory: true)
        Task.detached {
            let library =
                chosen.flatMap(SourceLibrary.init(root:)) ?? bundled.flatMap(SourceLibrary.init(root:))
            await MainActor.run {
                self.library = library
                self.libraryNote =
                    library.map {
                        "\($0.files.count) source and doc files"
                            + ($0.commit.map { " at commit \($0)" } ?? "")
                            + (chosen != nil ? " (\($0.root.lastPathComponent))" : " (built in)")
                    } ?? "No source snapshot: the model reads the bundle only. Use Source Folder… to add one."
            }
        }
    }

    func chooseSourceFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose an MLX-Minions checkout (ideally at the bundle's commit)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url, forKey: Self.sourceKey)
        loadLibrary(url)
    }

    func useBuiltInSource() {
        UserDefaults.standard.removeObject(forKey: Self.sourceKey)
        loadLibrary(nil)
    }

    // MARK: Investigation

    func start(bundle: DebugBundleReader, index: BundleIndex?, audit: BundleAudit?) {
        start(tools: DiagnosisTools(bundle: bundle, library: library))
    }

    /// D-130: diagnose a release build from its Feedback report and audit export.
    func start(feedback: FeedbackEvidence) {
        start(tools: DiagnosisTools(feedback: feedback, library: library))
    }

    private func start(tools: DiagnosisTools) {
        guard let picked = selected, !running else { return }
        steps = []
        notes = ""
        thinking = ""
        turn = 0
        expanded = []
        report = ""
        error = nil
        running = true
        let question =
            question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Diagnosis.defaultQuestion : question
        job = Task {
            do {
                let choice = picked
                let model: any ChatModel
                if let folder = choice.mlxFolder {
                    model = try await loadLocal(folder, name: choice.model)
                } else {
                    await unloadLocal()
                    model = try choice.chatModel()
                }
                for try await event in Diagnosis.run(
                    model: model,
                    modelID: choice.model,
                    tools: tools,
                    question: question,
                    contextTokens: choice.contextWindow
                ) {
                    handle(event)
                }
            } catch is CancellationError {
                steps.append(Step(title: "Stopped", detail: "", symbol: "stop.circle"))
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            running = false
        }
    }

    func stop() { job?.cancel() }

    /// Loads (or reuses) the MLX model in this process; another MLX model is unloaded first.
    private func loadLocal(_ folder: String, name: String) async throws -> MLXChatModel {
        if let local, local.folder == folder { return local.model }
        await unloadLocal()
        steps.append(Step(title: "Loading \(name)", detail: "MLX, in this app", symbol: "cpu"))
        let model = MLXChatModel(directory: URL(fileURLWithPath: folder, isDirectory: true))
        try await model.load()
        local = (folder, model)
        return model
    }

    private func unloadLocal() async {
        guard let local else { return }
        self.local = nil
        await local.model.unload()
    }

    private func handle(_ event: Diagnosis.Event) {
        switch event {
        case .step(let n):
            turn = n
            if !thinking.isEmpty { thinking += "\n\n" }
        case .reasoning(let t):
            thinking += t
            if thinking.count > 30_000 { thinking = String(thinking.suffix(24_000)) }
        case .text(let t): notes += t
        case .notesEnded:
            let text = notes.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { steps.append(Step(title: "Note", detail: text, symbol: "text.bubble")) }
            notes = ""
        case .toolCall(let name, let arguments):
            steps.append(Step(title: name, detail: arguments, symbol: "wrench.and.screwdriver"))
        case .toolResult(_, let result):
            if !steps.isEmpty { steps[steps.count - 1].detail += "\n\n" + result }
        case .emptyAnswer:
            steps.append(
                Step(title: "Empty reply: asked again for the report", detail: "", symbol: "arrow.clockwise")
            )
        case .compacted(let n):
            steps.append(
                Step(
                    title: "Shortened \(n) older results to fit the context",
                    detail: "",
                    symbol: "rectangle.compress.vertical"
                )
            )
        case .finished(let text):
            report = text
            notes = ""
        }
    }

    func toggle(_ step: Step) {
        if expanded.contains(step.id) { expanded.remove(step.id) } else { expanded.insert(step.id) }
    }

    func copyReport() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
    }

    func saveReport(named name: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = name.replacingOccurrences(of: ".zip", with: "") + "-diagnosis.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? Data(report.utf8).write(to: url, options: .atomic)
    }
}

/// The toolbar pill: like MLX-Minions' model pill, a menu of the models the reader can use.
struct DiagnosisModelPill: View {
    @Environment(DiagnosisModel.self) private var diagnosis
    @State private var adding = false
    @State private var address = ""
    @State private var problem: String?

    var body: some View {
        Menu {
            let engines = diagnosis.choices.filter { $0.source.hasPrefix("External engine") }
            let mlx = diagnosis.choices.filter { $0.mlxFolder != nil }
            let servers = diagnosis.choices.filter {
                !$0.source.hasPrefix("External engine") && $0.mlxFolder == nil
            }
            if !mlx.isEmpty { section("MLX-Minions Models (Run in This App)", mlx) }
            if !engines.isEmpty { section("MLX-Minions External Engines", engines) }
            if !servers.isEmpty { section("Running on This Mac or Network", servers) }
            if diagnosis.choices.isEmpty {
                Text(
                    "No models found. Download Qwen4 or Inkling 2 in MLX-Minions\u{2019} Setup, "
                        + "start a local server, or add an address."
                )
            }
            Divider()
            Button("Refresh") { Task { await diagnosis.refresh() } }
            Button("Add Server Address…") { adding = true }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: diagnosis.refreshing ? "arrow.triangle.2.circlepath" : "cpu")
                Text(diagnosis.selected?.model ?? "Choose a Model").lineLimit(1)
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.quaternary, in: Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.visible)
        .fixedSize()
        .help("The model that diagnoses bundles: on this Mac or your local network only")
        .sheet(isPresented: $adding) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Add Server Address").font(.headline)
                Text("An OpenAI-style server on this Mac or your local network, such as 192.168.1.20:8000.")
                    .font(.callout).foregroundStyle(.secondary)
                TextField("Address", text: $address).textFieldStyle(.roundedBorder)
                if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("Cancel") { adding = false }.keyboardShortcut(.cancelAction)
                    Button("Add") {
                        problem = diagnosis.addAddress(address)
                        if problem == nil { adding = false }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 420)
        }
    }

    @ViewBuilder private func section(_ title: String, _ items: [DiagnosisModelChoice]) -> some View {
        Section(title) {
            ForEach(items) { choice in
                Toggle(
                    isOn: Binding(
                        get: { diagnosis.selected == choice },
                        set: { if $0 { diagnosis.selected = choice } }
                    )
                ) {
                    Text(choice.model)
                    Text(choice.source)
                }
            }
        }
    }
}

/// D-128: ask the chosen model what went wrong; it reads the bundle and the source and writes a
/// report with evidence, the cause in the code and a proposed fix.
struct DiagnosePage: View {
    @Environment(ReaderModel.self) private var reader
    @Environment(DiagnosisModel.self) private var diagnosis

    var body: some View {
        @Bindable var diagnosis = diagnosis
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Ask a model on this Mac to find the cause and propose a fix")
                    .font(.headline)
                TextEditor(text: $diagnosis.question)
                    .font(.body)
                    .frame(height: 64)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
                HStack(spacing: 8) {
                    if diagnosis.running {
                        Button("Stop", systemImage: "stop.fill") { diagnosis.stop() }
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Diagnose", systemImage: "stethoscope") {
                            if let bundle = reader.bundle {
                                diagnosis.start(bundle: bundle, index: reader.index, audit: reader.audit)
                            } else if let feedback = reader.feedback {
                                diagnosis.start(feedback: feedback)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(diagnosis.selected == nil || !reader.isOpen)
                    }
                    DiagnosisModelPill()
                    Spacer()
                    Menu("Source") {
                        Text(diagnosis.libraryNote)
                        Divider()
                        Button("Use Source Folder…") { diagnosis.chooseSourceFolder() }
                        Button("Use Built-in Snapshot") { diagnosis.useBuiltInSource() }
                    }
                    .fixedSize()
                }
                Label(
                    sourceLine,
                    systemImage: sourceMatches ? "checkmark.circle" : "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(sourceMatches ? Color.secondary : Color.orange)
                Text(
                    reader.feedback == nil
                        ? "The bundle isn't redacted: it goes only to the model you chose, on this Mac or your local network. Nothing else leaves the reader."
                        : "The report was redacted on the tester's Mac. It and the audit export go only to the model you chose, on this Mac or your local network."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                if let error = diagnosis.error {
                    Label(error, systemImage: "xmark.octagon").font(.callout).foregroundStyle(.red)
                }
            }
            .padding(16)
            Divider()
            HSplitView {
                VSplitView {
                    List(diagnosis.steps) { step in
                        DisclosureGroup(
                            isExpanded: Binding(
                                get: { diagnosis.expanded.contains(step.id) },
                                set: { _ in diagnosis.toggle(step) }
                            )
                        ) {
                            Text(step.detail)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            // The whole row toggles, not just the triangle.
                            Label(step.title, systemImage: step.symbol)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(.rect)
                                .onTapGesture { diagnosis.toggle(step) }
                        }
                    }
                    .overlay {
                        if diagnosis.steps.isEmpty {
                            ContentUnavailableView(
                                "No Steps Yet",
                                systemImage: "list.bullet",
                                description: Text("Each search and read the model makes is listed here.")
                            )
                        }
                    }
                    .frame(minHeight: 160)
                    ThinkingPane()
                        .frame(minHeight: 120, idealHeight: 220)
                }
                .frame(minWidth: 240, idealWidth: 320)
                VStack(spacing: 0) {
                    ScrollView {
                        Group {
                            if diagnosis.report.isEmpty && diagnosis.notes.isEmpty {
                                ContentUnavailableView(
                                    "No Report Yet",
                                    systemImage: "doc.text.magnifyingglass",
                                    description: Text("Choose a model and click Diagnose.")
                                )
                            } else {
                                MarkdownReport(
                                    text: diagnosis.report.isEmpty ? diagnosis.notes : diagnosis.report
                                )
                            }
                        }
                        .padding(16)
                    }
                    Divider()
                    HStack {
                        Button("Copy Report", systemImage: "doc.on.doc") { diagnosis.copyReport() }
                        Button("Save Report…", systemImage: "square.and.arrow.down") {
                            diagnosis.saveReport(named: reader.title)
                        }
                        Spacer()
                    }
                    .disabled(diagnosis.report.isEmpty)
                    .padding(8)
                }
                .frame(minWidth: 360)
            }
        }
    }

    /// The commit of the build that was diagnosed: the bundle's, or the report's (by commit or
    /// by build number through the snapshot's BUILD_COMMITS).
    private var evidenceCommit: String? {
        if let sha = reader.bundle?.manifest.app.gitSHA { return sha }
        guard let f = reader.feedback else { return nil }
        return f.commit ?? f.build.flatMap { diagnosis.library?.buildCommits[$0] }
    }

    private var sourceMatches: Bool {
        guard let commit = diagnosis.library?.commit, let sha = evidenceCommit else { return false }
        return Diagnosis.sameCommit(commit, sha)
    }

    private var sourceLine: String {
        guard let library = diagnosis.library else { return diagnosis.libraryNote }
        let what = reader.feedback == nil ? "bundle" : "report"
        guard let sha = evidenceCommit else {
            return
                "Source is commit \(library.commit ?? "unknown"); the \(what)'s commit is unknown, so line numbers may differ."
        }
        return sourceMatches
            ? "Source at the \(what)'s commit (\(library.commit ?? sha))."
            : "Source is commit \(library.commit ?? "unknown"); the \(what) is \(sha). Line numbers may differ: Source ▸ Use Source Folder… with a checkout at \(sha) is better."
    }

}

/// The model's reasoning and working notes as they stream, so a long diagnosis shows progress.
struct ThinkingPane: View {
    @Environment(DiagnosisModel.self) private var diagnosis

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Label("Thinking", systemImage: "brain").font(.subheadline.weight(.semibold))
                if diagnosis.turn > 0 {
                    Text("step \(diagnosis.turn)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if diagnosis.running { ProgressView().controlSize(.mini) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    Text(live.isEmpty ? placeholder : live)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    Color.clear.frame(height: 1).id("end")
                }
                .onChange(of: live) { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }

    /// The latest ~4,000 characters, from a line start: a very tall Text doesn't render.
    private var live: String {
        let notes = diagnosis.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = notes.isEmpty ? diagnosis.thinking : diagnosis.thinking + "\n\n" + notes
        guard all.count > 4_000 else { return all }
        let tail = all.suffix(4_000)
        let start = tail.firstIndex(of: "\n").map { tail.index(after: $0) } ?? tail.startIndex
        return "\u{2026}\n" + tail[start...]
    }

    private var placeholder: String {
        diagnosis.running
            ? "Waiting for the model\u{2026}" : "The model\u{2019}s reasoning streams here while it works."
    }
}

/// The report rendered as Markdown: headings, paragraphs, list items and code blocks
/// (`ReportMarkdown`), with inline styling from `AttributedString(markdown:)`.
struct MarkdownReport: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(ReportMarkdown.blocks(text).enumerated()), id: \.offset) { _, block in
                view(block)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func view(_ block: ReportMarkdown.Block) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(inline(text))
                .font(level <= 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                .padding(.top, level <= 2 ? 6 : 2)
        case .paragraph(let text):
            Text(inline(text)).fixedSize(horizontal: false, vertical: true)
        case .bullet(let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker).foregroundStyle(.secondary)
                Text(inline(text)).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 8)
        case .code(_, let text):
            ScrollView(.horizontal) {
                Text(text)
                    .font(.system(.callout, design: .monospaced))
                    .fixedSize()
                    .padding(10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
        }
    }

    private func inline(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
    }
}
