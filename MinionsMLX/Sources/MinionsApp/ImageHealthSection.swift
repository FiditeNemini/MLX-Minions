import MinionsCore
import MinionsEngine
import SwiftUI

/// p8-image-health (OP-002, D-049).
extension AppModel {
    /// For the life of the window: a check at launch, then every 10 minutes (the monitor decides),
    /// healing only while no task runs.
    func watchImageHealth() async {
        while !Task.isCancelled {
            if let report = await imageHealth.tick() { sandboxHealth = report }
            try? await Task.sleep(for: .seconds(60))
        }
    }

    /// Settings ▸ Sandbox ▸ Check Now: skips a failed pull's back-off, still waits for idle.
    func checkImageHealth() async {
        sandboxHealth = await imageHealth.heal(force: true)
    }
}

struct ImageHealthSection: View {
    @Environment(AppModel.self) private var model
    @State private var checking = false

    var body: some View {
        Section {
            if let report = model.sandboxHealth {
                if report.images.isEmpty {
                    Text("This sandbox runtime has no images to check.").foregroundStyle(.secondary)
                }
                ForEach(report.images) { image in
                    LabeledContent {
                        Label(text(image.condition), systemImage: symbol(image.condition))
                            .foregroundStyle(image.condition == .ready ? Color.secondary : Color.orange)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(image.isToolset ? "Toolset \(image.name)" : image.name)
                            Text(String(image.image.digest.prefix(19)) + "…")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("settings.sandbox.image.\(image.name)")
                }
                if let repair = report.lastRepair {
                    Text(repair).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Text("Checked \(report.checkedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Check Now") {
                        Task {
                            checking = true
                            await model.checkImageHealth()
                            checking = false
                        }
                    }
                    .disabled(checking)
                    .accessibilityIdentifier("settings.sandbox.checkImages")
                }
            } else {
                ProgressView().controlSize(.small)
            }
        } header: {
            // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
            Group {
                Text("Images")
            }
            .tweakTag("settings.sandbox.images")
        } footer: {
            Text(
                "Checked at launch and every 10 minutes. When nothing is running, a missing toolchain image is downloaded by its pinned digest, so sandbox tasks don't wait for it. A missing toolset image needs Approve Build again on the Toolsets page; nothing is deleted."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func text(_ condition: ImageCondition) -> String {
        switch condition {
        case .ready: "Ready"
        case .missing: "Missing"
        case .wrongBuild: "Not the pinned build"
        case .unknown: "Can't check (service stopped)"
        }
    }

    private func symbol(_ condition: ImageCondition) -> String {
        condition == .ready ? "checkmark.circle" : "exclamationmark.triangle"
    }
}
