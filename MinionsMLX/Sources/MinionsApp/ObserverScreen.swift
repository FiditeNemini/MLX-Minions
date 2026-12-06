import AppKit
import MinionsCore
import MinionsEngine
import MinionsWeb
import SwiftUI

/// p7-observer slice 1 (OB-002, D-052): a read-only board for a browser on this Mac.
extension AppModel {
    static let observerKey = "observer.enabled"
    static let observerPortKey = "observer.port"
    /// D-057: opt-in, off by default: other devices on the network may open the board too.
    static let observerLANKey = "observer.lan"
    /// D-061 (user): viewers see agents' names; on unless the user switches it off.
    static let observerNamesKey = "observer.agentNames"

    static var observerShowsNames: Bool {
        UserDefaults.standard.object(forKey: observerNamesKey) as? Bool ?? true
    }

    /// Gives the observer the agents' names, or none when the user hides them.
    func syncObserverNames() async {
        let names =
            Self.observerShowsNames
            ? Dictionary(agents.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }) : [:]
        await observer.setAgentNames(names)
    }

    /// p7-themes: viewers are offered the app's themes, the current one preselected.
    func syncObserverThemes() {
        observer.setThemes(themes.observerThemes, preselected: themeID.rawValue.lowercased())
    }

    func setObserverNames(_ on: Bool) async {
        UserDefaults.standard.set(on, forKey: Self.observerNamesKey)
        await syncObserverNames()
    }

    func startObserverIfOn() async {
        if UserDefaults.standard.bool(forKey: Self.observerKey) { _ = await setObserver(true) }
    }

    /// D-057: switches LAN access; a running observer restarts on the same port (viewers keep
    /// their sign-in: the code doesn't change).
    func setObserverLAN(_ lan: Bool) async -> String? {
        UserDefaults.standard.set(lan, forKey: Self.observerLANKey)
        guard observerURL != nil else { return nil }
        observer.stop()
        return await setObserver(true)
    }

    /// Nil when done, else why not.
    func setObserver(_ on: Bool) async -> String? {
        UserDefaults.standard.set(on, forKey: Self.observerKey)
        guard on else {
            observer.stop()
            observerURL = nil
            observerLANURLs = []
            return nil
        }
        syncObserverThemes()
        do {
            let preferred = UInt16(exactly: UserDefaults.standard.integer(forKey: Self.observerPortKey))
            let port = try await observer.start(
                preferredPort: preferred == 0 ? nil : preferred,
                lan: UserDefaults.standard.bool(forKey: Self.observerLANKey)
            )
            UserDefaults.standard.set(Int(port), forKey: Self.observerPortKey)
            observerURL = observer.url
            observerLANURLs = observer.lanURLs
            if agents.isEmpty { await loadAgents() } else { await syncObserverNames() }
            return nil
        } catch {
            UserDefaults.standard.set(false, forKey: Self.observerKey)
            return "The observer couldn't start: \(error.localizedDescription)"
        }
    }
}

extension AppModel {
    func observerRecordings() async -> [ObserverRecording] {
        (try? await engine.stores.recordings.recordings()) ?? []
    }

    /// Nil when saved (and viewers see it), else why not.
    func saveRecording(_ recording: ObserverRecording) async -> String? {
        do {
            try await engine.stores.recordings.save(recording)
            try await observer.reloadRecordings()
            return nil
        } catch {
            return AppModel.message(error)
        }
    }

    func deleteRecording(_ id: UUID) async {
        try? await engine.stores.recordings.delete(id: id)
        try? await observer.reloadRecordings()
    }
}

struct ObserverScreen: View {
    @Environment(AppModel.self) private var model
    @State private var code = ""
    @State private var viewers = 0
    @State private var problem: String?
    @State private var on = UserDefaults.standard.bool(forKey: AppModel.observerKey)
    @State private var lan = UserDefaults.standard.bool(forKey: AppModel.observerLANKey)
    @State private var names = AppModel.observerShowsNames

    var body: some View {
        Form {
            Section {
                Toggle("Show the board in a browser", isOn: $on)
                    .onChange(of: on) { Task { problem = await model.setObserver(on) } }
                    .accessibilityIdentifier("observer.enabled")
                if let url = model.observerURL {
                    LabeledContent("Address") {
                        HStack {
                            Text(url.absoluteString).textSelection(.enabled).font(.body.monospaced())
                            Button("Open") { NSWorkspace.shared.open(url) }
                                .accessibilityIdentifier("observer.open")
                        }
                    }
                    LabeledContent("Viewer code") {
                        HStack {
                            Text(code).font(.body.monospaced()).textSelection(.enabled)
                                .accessibilityIdentifier("observer.code")
                            Button("Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(code, forType: .string)
                            }
                            Button("New Code") { code = model.observer.newCode() }
                                .help("Signs every viewer out")
                                .accessibilityIdentifier("observer.newCode")
                        }
                    }
                    LabeledContent("Watching now", value: "\(viewers)")
                }
                Toggle("Show agent names to viewers", isOn: $names)
                    .onChange(of: names) { Task { await model.setObserverNames(names) } }
                    .help("Off: viewers see Agent A, Agent B… instead")
                    .accessibilityIdentifier("observer.names")
                    .tweakTag("observer.settings.names")
                Toggle("Let other devices on this network watch", isOn: $lan)
                    .onChange(of: lan) { Task { problem = await model.setObserverLAN(lan) } }
                    .accessibilityIdentifier("observer.lan")
                    .tweakTag("observer.settings.lan")
                if lan {
                    if model.observerLANURLs.isEmpty, model.observerURL != nil {
                        Text("This Mac has no private network address right now.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    ForEach(model.observerLANURLs, id: \.self) { url in
                        LabeledContent("On your network") {
                            Text(url.absoluteString).textSelection(.enabled).font(.body.monospaced())
                        }
                    }
                    Text(
                        "macOS may ask whether MLX-Minions may accept incoming connections: allow it for the board to be reachable. The connection is plain HTTP: someone watching your network could see the viewer code and the board, so use this only on a network you trust, and click New Code afterwards."
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
                if let problem { Text(problem).foregroundStyle(.red).font(.callout) }
            } header: {
                // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
                Group {
                    Text("Observer")
                }
                .tweakTag("observer.settings")
            } footer: {
                Text(
                    "A live board of your tasks' progress (queued, running, waiting, finished) for a browser on this Mac, for example on a second screen, or (if you allow it) on another device on your network. Viewers sign in with the code and see each task's state and counts and which agent runs it (by name, or as a letter if you hide names): no requests, answers or files. New Code signs everyone out."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            RecordingsSection()
        }
        .formStyle(.grouped)
        .formColumn()
        .padding()
        .onAppear { refresh() }
        .onChange(of: model.statusTick) { refresh() }
        .onChange(of: model.observerURL) { refresh() }
        .tweakTag("observer.page")
    }

    private func refresh() {
        code = model.observer.access.code
        viewers = model.observer.viewerCount
    }
}

/// OB-003: up to five date ranges viewers can replay (content-free events only).
private struct RecordingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var recordings: [ObserverRecording] = []
    @State private var name = ""
    @State private var from = Calendar.current.startOfDay(for: Date())
    @State private var to = Date()
    @State private var problem: String?

    var body: some View {
        Section {
            ForEach(recordings) { recording in
                HStack {
                    VStack(alignment: .leading) {
                        Text(recording.name)
                        Text(
                            "\(recording.from.formatted(date: .abbreviated, time: .shortened)) – \(recording.to.formatted(date: .abbreviated, time: .shortened))"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove", systemImage: "minus.circle") {
                        Task {
                            await model.deleteRecording(recording.id)
                            await reload()
                        }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                }
            }
            if recordings.count < ObserverRecording.maxCount {
                TextField("Name", text: $name, prompt: Text("e.g. Monday's run"))
                    .accessibilityIdentifier("observer.recording.name")
                DatePicker("From", selection: $from)
                DatePicker("To", selection: $to)
                HStack {
                    if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
                    Spacer()
                    Button("Share Recording") {
                        Task {
                            problem = await model.saveRecording(
                                ObserverRecording(name: name, from: from, to: to)
                            )
                            if problem == nil { name = "" }
                            await reload()
                        }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("observer.recording.add")
                }
            }
        } header: {
            // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
            Group {
                Text("Recordings")
            }
            .task { await reload() }
            .tweakTag("observer.recordings")
        } footer: {
            Text(
                "Up to \(ObserverRecording.maxCount) time ranges viewers can replay on the board (Replay menu). They replay the same states and counts as the live board, nothing more."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func reload() async { recordings = await model.observerRecordings() }
}
