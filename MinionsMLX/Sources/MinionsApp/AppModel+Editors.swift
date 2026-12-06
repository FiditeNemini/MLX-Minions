import Foundation
import MinionsCore
import MinionsEngine
import MinionsPresentation
import MinionsStore

/// xcode-acp step 3 (D-110): Settings ▸ Editors lets an editor such as Xcode use this running
/// app through `minions-mlx acp --app`, so its models stay loaded and the editor's tasks show
/// on the Tasks page. Off by default; the socket is owner-only and goes away when turned off.
extension AppModel {
    static let editorsKey = "editors.acp.enabled"

    /// The program an editor launches (inside this app's bundle).
    var editorExecutable: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/minions-mlx").path
    }

    func startEditorsIfOn() async {
        if UserDefaults.standard.bool(forKey: Self.editorsKey) { await setEditors(true) }
    }

    /// Turns editor access on or off. On adds the Xcode agents this app doesn't have yet.
    func setEditors(_ on: Bool) async {
        UserDefaults.standard.set(on, forKey: Self.editorsKey)
        editorsServer?.stop()
        editorsServer = nil
        editorsProblem = nil
        guard on else { return }
        await addXcodeAgents()
        let stores = engine.stores
        let queue = queue
        let version =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let makeAgent: @Sendable (String?, @escaping @Sendable (String) -> Void) -> ACPAgent = { name, send in
            ACPAgent(
                configuration: .init(
                    agentName: name ?? TeamTemplate.xcodeAssistantName,
                    grants: ACPAgent.editorGrants,
                    version: version
                ),
                stores: stores,
                queue: queue,
                send: send
            )
        }
        let server = ACPSocketServer(
            path: ACPSocketServer.path(in: MinionsStores.defaultDirectory()),
            log: { AppModel.editorsLog.info("\($0, privacy: .public)") },
            makeAgent: makeAgent
        )
        do {
            try server.start()
            editorsServer = server
        } catch {
            editorsProblem = error.localizedDescription
        }
    }

    /// The default Xcode Assistant and the Xcode & Swift team, where their names aren't taken.
    func addXcodeAgents() async {
        do {
            if !agents.contains(where: {
                $0.name.caseInsensitiveCompare(TeamTemplate.xcodeAssistantName) == .orderedSame
            }) {
                try await engine.stores.agents.saveAgent(TeamTemplate.xcodeAssistant())
            }
            for agent in agents {
                let upgraded = TeamTemplate.upgradingStepOneAssistant(agent)
                if upgraded != agent { try await engine.stores.agents.saveAgent(upgraded) }
            }
            await loadAgents()
        } catch {
            report(error, doing: "add the Xcode assistant")
        }
        if let team = TeamTemplate.all.first(where: { $0.name == TeamTemplate.xcodeSwift }) {
            await addTeam(team)
        }
    }
}
