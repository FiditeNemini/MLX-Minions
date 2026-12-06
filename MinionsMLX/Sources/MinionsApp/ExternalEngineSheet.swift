import MinionsEngine
import MinionsPresentation
import SwiftUI

/// external-engine (D-101): a model served by another program (oMLX, LM Studio, llama-server…)
/// on this Mac or the local network, in the OpenAI or the Claude style.
struct ExternalEngineSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = "127.0.0.1:8000"
    @State private var flavour: ExternalEngineSpec.Flavour = .openAI
    @State private var modelID = ""
    @State private var key = ""
    @State private var context = ExternalEngineSpec.defaultContext
    @State private var listed: [String] = []
    @State private var status: String?
    @State private var working = false

    private var spec: ExternalEngineSpec {
        ExternalEngineSpec(flavour: flavour, address: address, model: modelID, contextWindow: context)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add External Engine").font(.title2.weight(.semibold))
            Text(
                "Use a model another program serves, such as oMLX or LM Studio, on this Mac or another one on your network. It appears with your other models; nothing is installed."
            )
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Name", text: $name, prompt: Text("Inkling2 Mini on oMLX"))
                    .accessibilityIdentifier("engine.name")
                VStack(alignment: .leading, spacing: 2) {
                    TextField("Address", text: $address, prompt: Text("192.168.1.20:8000"))
                        .accessibilityIdentifier("engine.address")
                    Text(EndpointAddress.note(for: address)).font(.caption).foregroundStyle(.secondary)
                }
                Picker("API style", selection: $flavour) {
                    ForEach(ExternalEngineSpec.Flavour.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                SecureField("API key", text: $key, prompt: Text("Optional; kept in the Keychain"))
                HStack {
                    TextField("Model", text: $modelID, prompt: Text("the id the server serves"))
                        .accessibilityIdentifier("engine.model")
                    if !listed.isEmpty {
                        Picker("", selection: $modelID) {
                            ForEach(listed, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 200)
                    }
                    Button("Fetch Models") { fetch() }.disabled(
                        working || EndpointAddress.normalize(address) == nil
                    )
                }
                Picker("Context", selection: $context) {
                    ForEach(ContextLimitChoices.sizes, id: \.self) {
                        Text(ContextLimitChoices.label($0)).tag($0)
                    }
                }
            }
            .formStyle(.grouped)
            if let status {
                Text(status).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("engine.status")
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Test") { test() }.disabled(working || problem != nil)
                Button("Add") { add() }
                    .buttonStyle(.borderedProminent)
                    .disabled(working || problem != nil || name.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("engine.add")
            }
        }
        .padding(20)
        .frame(minWidth: 560, idealWidth: 620)
        .tweakTag("settings.models.engine.sheet")
    }

    private var problem: String? {
        do { try spec.validate() } catch { return "\(error)" }
        return nil
    }

    private func fetch() {
        working = true
        Task {
            let (ids, why) = await model.engineModels(spec, key: key)
            if let why {
                status = why
            } else {
                listed = ids
                if modelID.isEmpty || !ids.contains(modelID) { modelID = ids[0] }
                status = "The server serves \(ids.count) model\(ids.count == 1 ? "" : "s")."
            }
            working = false
        }
    }

    private func test() {
        working = true
        Task {
            status = await model.testEngine(spec, key: key)
            working = false
        }
    }

    private func add() {
        working = true
        Task {
            if let why = await model.addExternalEngine(name: name, spec: spec, key: key) {
                status = why
                working = false
            } else {
                dismiss()
            }
        }
    }
}
