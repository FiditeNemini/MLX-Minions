import MinionsEngine
import MinionsPresentation
import MinionsWeb
import SwiftUI
import UniformTypeIdentifiers

/// Settings ▸ Web ▸ Exit (ST-005, D-050, D-054): how the app's proxy reaches sites, app-wide.
/// Direct, the MLX-Minions exit container (WireGuard, Tor or both), or the user's own SOCKS5.
struct ExitSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var ownAddress = ""
    @State private var check: String?
    @State private var importing = false
    @State private var importProblem: String?
    @State private var piaUser = ""
    @State private var piaPassword = ""
    @State private var piaProblem: String?
    @State private var regions: [PIARegion] = []
    @State private var loadingRegions = false

    var body: some View {
        @Bindable var model = model
        Section {
            Picker(
                "Exit",
                selection: Binding(
                    get: { model.web.chosenExit },
                    set: { kind in
                        model.web.exitKind = kind
                        if kind == .ownSocks, model.web.exitSocks == nil {
                            model.web.exitSocks = ownAddress.trimmingCharacters(in: .whitespaces)
                        }
                        check = nil
                    }
                )
            ) {
                ForEach(WebSettings.ExitKind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.radioGroup)
            .accessibilityIdentifier("settings.web.exit")
            .tweakTag("settings.web.exit.kind")

            switch model.web.chosenExit {
            case .direct: EmptyView()
            case .managed: managed
            case .ownSocks: own
            }
        } header: {
            // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
            Text("Exit")
                .tweakTag("settings.web.exit")
                .onAppear { ownAddress = model.web.exitSocks ?? "" }
                .fileImporter(
                    isPresented: $importing,
                    allowedContentTypes: [.init(filenameExtension: "conf") ?? .plainText, .plainText, .data]
                ) { result in
                    guard case .success(let url) = result else { return }
                    Task { importProblem = await model.importWireGuard(from: url) }
                }
        } footer: {
            Text(footer)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var managed: some View {
        @Bindable var model = model
        Picker("Mode", selection: Binding(get: { model.web.mode }, set: { model.web.managedMode = $0 })) {
            ForEach(ManagedExitMode.allCases) { Text($0.title).tag($0) }
        }
        .accessibilityIdentifier("settings.web.exitMode")
        .tweakTag("settings.web.exit.mode")

        if model.web.mode.usesVPN {
            Picker("VPN", selection: Binding(get: { model.web.source }, set: { model.web.vpnSource = $0 })) {
                ForEach(VPNSource.allCases) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("settings.web.vpnSource")
            .tweakTag("settings.web.exit.vpnSource")
            switch model.web.source {
            case .wireGuardFile: wireGuardFile
            case .pia: piaAccount
            }
        }

        HStack {
            status
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Restart") { Task { await model.restartExit() } }
                .disabled(!model.web.enabled || isStarting)
                .accessibilityIdentifier("settings.web.exitRestart")
        }
        .tweakTag("settings.web.exit.status")
        if !model.web.enabled {
            Text("It starts when web access is on.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var wireGuardFile: some View {
        LabeledContent("WireGuard") {
            HStack {
                Text(model.web.wireGuardSummary?.description ?? "No config imported")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .foregroundStyle(model.web.wireGuardSummary == nil ? Color.orange : Color.secondary)
                Button(model.web.wireGuardSummary == nil ? "Import…" : "Replace…") { importing = true }
                    .accessibilityIdentifier("settings.web.wireguardImport")
                if model.web.wireGuardSummary != nil {
                    Button("Remove") { Task { await model.removeWireGuard() } }
                }
            }
        }
        .tweakTag("settings.web.exit.wireguard")
        if let ignored = model.web.wireGuardSummary?.ignoredKeys, !ignored.isEmpty {
            Text("Ignored (they only configure a host interface): \(ignored.joined(separator: ", ")).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if let importProblem {
            Label(importProblem, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    /// D-055: PIA has no config files; the exit signs in and registers a key for the region.
    @ViewBuilder private var piaAccount: some View {
        if model.web.piaAccountSaved == true {
            LabeledContent("Account") {
                HStack {
                    Label("Saved in the Keychain", systemImage: "key")
                        .foregroundStyle(.secondary)
                    Button("Remove") { Task { await model.removePIAAccount() } }
                        .accessibilityIdentifier("settings.web.piaRemove")
                }
            }
            .tweakTag("settings.web.exit.piaAccount")
        } else {
            TextField("PIA username", text: $piaUser, prompt: Text("Required"))
                .textContentType(.username)
                .accessibilityIdentifier("settings.web.piaUser")
                .tweakTag("settings.web.exit.piaUser")
            SecureField("PIA password", text: $piaPassword, prompt: Text("Required"))
                .textContentType(.password)
                .onSubmit { savePIA() }
                .accessibilityIdentifier("settings.web.piaPassword")
                .tweakTag("settings.web.exit.piaPassword")
            HStack {
                Spacer()
                Button("Save to Keychain") { savePIA() }
                    .disabled(piaUser.trimmingCharacters(in: .whitespaces).isEmpty || piaPassword.isEmpty)
                    .accessibilityIdentifier("settings.web.piaSave")
            }
        }
        if let piaProblem {
            Label(piaProblem, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.red)
        }
        LabeledContent("Region") {
            HStack {
                if regions.isEmpty {
                    Text(model.web.piaRegion?.name ?? "None chosen")
                        .foregroundStyle(model.web.piaRegion == nil ? Color.orange : Color.secondary)
                } else {
                    Picker(
                        "Region",
                        selection: Binding(
                            get: { model.web.piaRegion?.id ?? "" },
                            set: { id in model.web.piaRegion = regions.first { $0.id == id } }
                        )
                    ) {
                        if model.web.piaRegion == nil { Text("Choose…").tag("") }
                        ForEach(regions) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("settings.web.piaRegion")
                }
                Button(regions.isEmpty ? "Load Regions" : "Reload") { loadRegions() }
                    .disabled(loadingRegions)
                    .accessibilityIdentifier("settings.web.piaLoadRegions")
                if loadingRegions { ProgressView().controlSize(.small) }
            }
        }
        .tweakTag("settings.web.exit.piaRegion")
    }

    private func savePIA() {
        let user = piaUser
        let password = piaPassword
        Task {
            piaProblem = await model.savePIAAccount(user: user, password: password)
            if piaProblem == nil {
                piaUser = ""
                piaPassword = ""
            }
        }
    }

    private func loadRegions() {
        loadingRegions = true
        piaProblem = nil
        Task {
            defer { loadingRegions = false }
            do { regions = try await model.loadPIARegions() } catch {
                piaProblem = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            }
        }
    }

    private var isStarting: Bool { if case .starting = model.exitState { true } else { false } }

    @ViewBuilder private var status: some View {
        switch model.exitState {
        case .off:
            Label("Not running", systemImage: "circle")
                .foregroundStyle(.secondary)
        case .starting(let mode):
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(mode.usesTor ? "Starting… (Tor takes about 15 s)" : "Starting…")
            }
            .foregroundStyle(.secondary)
        case .ready(let mode, let endpoints):
            Label(readyText(mode, endpoints), systemImage: "checkmark.shield")
                .foregroundStyle(.green)
        case .failed(let why):
            Label(why, systemImage: "xmark.octagon")
                .foregroundStyle(.red)
                .lineLimit(3)
        }
    }

    private func readyText(_ mode: ManagedExitMode, _ endpoints: ManagedExitEndpoints) -> String {
        switch mode {
        case .vpn: "Carrying traffic through the VPN"
        case .tor: "Tor connected; ordinary sites go direct (onion sites aren't opened yet)"
        case .vpnAndTor, .torOverVPN: "VPN carrying traffic; Tor connected"
        }
    }

    @ViewBuilder private var own: some View {
        @Bindable var model = model
        HStack {
            TextField("SOCKS5 address", text: $ownAddress, prompt: Text("127.0.0.1:1080"))
                .onSubmit { useOwn() }
                .accessibilityIdentifier("settings.web.exitAddress")
            Button("Use") { useOwn() }
                .disabled(SocksEndpoint(ownAddress) == nil)
            Button("Check") {
                Task {
                    check = "Checking…"
                    do {
                        try await model.mlx.webFetcher.checkExit()
                        check = "The exit carries traffic (looked up dns.google through it)."
                    } catch {
                        check = "The exit doesn't work: \(error.localizedDescription)"
                    }
                }
            }
            .disabled(model.web.exit.socks == nil)
        }
        .tweakTag("settings.web.exitAddress")
        if model.web.exit.isClosed {
            Text("Enter an IP address and port, e.g. 127.0.0.1:1080. Until then web requests are refused.")
                .font(.caption)
                .foregroundStyle(.orange)
        }
        if let check { Text(check).font(.caption).foregroundStyle(.secondary) }
    }

    private func useOwn() {
        guard SocksEndpoint(ownAddress) != nil else { return }
        model.web.exitSocks = ownAddress.trimmingCharacters(in: .whitespaces)
        check = nil
    }

    private var footer: String {
        switch model.web.chosenExit {
        case .direct:
            "The app's proxy connects to sites itself."
        case .managed:
            "MLX-Minions runs its own exit in a container on this Mac: WireGuard for ordinary sites (your VPN provider's config file, or your PIA account, kept in the Keychain), Tor for onion sites, or both. Every lookup and connection goes through it; while it isn't carrying traffic, web requests are refused rather than sent direct. The same address checks apply."
        case .ownSocks:
            "Every lookup and connection goes through the SOCKS5 server your VPN client runs on this Mac; if it is down, requests fail rather than go direct. The same address checks apply."
        }
    }
}
