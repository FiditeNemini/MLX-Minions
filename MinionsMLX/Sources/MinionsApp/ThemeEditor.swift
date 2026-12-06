import AppKit
import MinionsPresentation
import SwiftUI

/// The Theme Editor window (theme-editor): a mock of the app drawn from the theme being edited;
/// click a part to edit its values on the right. Save writes the theme's JSON file in the
/// Themes folder (the same file the app loads), and the app picks it up at once.
struct ThemeEditorWindow: View {
    @Environment(AppModel.self) private var model
    @State private var draft: ThemeDraft?
    @State private var part: ThemePart = .window
    @State private var outcome: String?

    var body: some View {
        Group {
            if let id = model.editingTheme, draft != nil {
                HStack(spacing: 0) {
                    ThemeMock(spec: draft!.spec, dark: draft!.mode == .dark, selection: $part)
                        .padding(20)
                        .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                        .tweakTag("themeEditor.mock")
                    Divider()
                    ThemeInspector(
                        draft: Binding(get: { draft! }, set: { draft = $0 }),
                        part: part,
                        outcome: outcome,
                        save: {
                            outcome = model.saveTheme(draft!, id: id)
                            if let saved = model.themes.themes.first(where: { $0.id == id }) {
                                draft = ThemeDraft(saved)
                            }
                        }
                    )
                    .frame(width: 340)
                    .tweakTag("themeEditor.inspector")
                }
            } else {
                ContentUnavailableView(
                    "No Theme Open",
                    systemImage: "paintpalette",
                    description: Text("Settings ▸ Appearance ▸ Edit… opens a theme here.")
                )
            }
        }
        .frame(minWidth: 820, minHeight: 560)
        .task(id: model.editingTheme) {
            outcome = nil
            draft = model.editingTheme.map { ThemeDraft(model.themes.spec($0)) }
        }
    }
}

// MARK: - The mock layout

/// The app in miniature, drawn only from the palette, so every colour is visible and clickable.
private struct ThemeMock: View {
    let spec: ThemeSpec
    let dark: Bool
    @Binding var selection: ThemePart

    var body: some View {
        let p = spec.palette(dark: dark) ?? ThemeCatalog.nativeStarter.palette(dark: dark)!
        let radius = CGFloat(spec.cornerRadius)
        let text = Color(p.text)
        ZStack {
            ThemeBackdrop(palette: p)
            VStack(spacing: 0) {
                // Toolbar
                HStack {
                    Text("MLX-Minions").font(.headline).fontDesign(Font.Design(spec.headingTypeface))
                    Spacer()
                    Capsule().fill(text.opacity(0.12)).frame(width: 120, height: 20)
                        .overlay(Text("model · idle").font(.caption).foregroundStyle(text.opacity(0.8)))
                }
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(text.opacity(0.04))
                HStack(spacing: 0) {
                    sidebar(p, text: text)
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Tasks")
                            .font(.title2.weight(.semibold))
                            .fontDesign(Font.Design(spec.headingTypeface))
                            .padding(4)
                            .part(.heading, selection: $selection)
                        card(p, radius: radius, text: text)
                        well(p, radius: radius, text: text)
                        Spacer(minLength: 0)
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .foregroundStyle(text)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator))
        .part(.window, selection: $selection, container: true)
        .overlay(alignment: .topTrailing) {
            if selection == .window { SelectedBadge(title: "Window") }
        }
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    private func sidebar(_ p: ThemePalette, text: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(["Dashboard", "Agents", "Tasks", "Artifacts", "Audit"].enumerated()), id: \.offset)
            { i, name in
                let selected = i == 2
                Text(name)
                    .font(.callout)
                    .fontDesign(Font.Design(spec.bodyTypeface))
                    .foregroundStyle(selected ? .white : text)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: min(spec.cornerRadius, 8)).fill(Color(p.accent))
                        }
                    }
                    .onTapGesture { selection = selected ? .accent : .text }
            }
            Spacer()
        }
        .padding(10)
        .frame(width: 130)
        .background(text.opacity(0.05))
    }

    private func card(_ p: ThemePalette, radius: CGFloat, text: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Summarise the release notes")
                .font(.headline)
                .fontDesign(Font.Design(spec.headingTypeface))
                .part(.heading, selection: $selection)
            Text("The agent read 3 files and wrote a short summary with the changes that matter.")
                .font(.body)
                .fontDesign(Font.Design(spec.bodyTypeface))
                .fixedSize(horizontal: false, vertical: true)
                .part(.text, selection: $selection)
            HStack(spacing: 10) {
                Text("Review Changes")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: min(radius, 10)).fill(Color(p.accent)))
                Text("Open the task").font(.callout).foregroundStyle(Color(p.accent)).underline()
                Spacer()
                Capsule().fill(Color(p.accent)).frame(width: 36, height: 20)
                    .overlay(alignment: .trailing) { Circle().fill(.white).frame(width: 16).padding(2) }
            }
            .part(.accent, selection: $selection)
        }
        .padding(14)
        .background {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            ZStack {
                if p.glassCards {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(Color(p.surface).opacity(0.45))
                } else {
                    shape.fill(Color(p.surface))
                }
                shape.strokeBorder(Color(p.stroke))
            }
        }
        .part(.card, selection: $selection, container: true)
    }

    private func well(_ p: ThemePalette, radius: CGFloat, text: Color) -> some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(Color(p.well))
            .frame(height: 90)
            .overlay(Text("Preview").font(.callout).foregroundStyle(text.opacity(0.6)))
            .part(.well, selection: $selection)
    }
}

private struct SelectedBadge: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.accentColor))
            .padding(6)
    }
}

extension View {
    /// Makes a region of the mock selectable: a click selects `part`, the selection is outlined.
    fileprivate func part(
        _ part: ThemePart,
        selection: Binding<ThemePart>,
        container: Bool = false
    ) -> some View {
        self
            .overlay {
                if selection.wrappedValue == part {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
                        .padding(-4)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { selection.wrappedValue = part }
            // Its own element with a press action (VoiceOver, keyboard, tests); a container keeps
            // its inner parts as separate elements.
            .accessibilityElement(children: container ? .contain : .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Edit \(part.title)")
            .accessibilityAction { selection.wrappedValue = part }
            .accessibilityIdentifier("themeEditor.part.\(part.rawValue)")
    }
}

// MARK: - Inspector

private struct ThemeInspector: View {
    @Binding var draft: ThemeDraft
    let part: ThemePart
    let outcome: String?
    let save: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Theme") {
                    TextField("Name", text: $draft.name)
                        .accessibilityIdentifier("themeEditor.name")
                    TextField("Description", text: $draft.blurb, axis: .vertical).lineLimit(1...3)
                    Picker("Appearance", selection: $draft.appearance) {
                        Text("Light").tag(ThemeAppearance.light)
                        Text("Dark").tag(ThemeAppearance.dark)
                        Text("Follows macOS").tag(ThemeAppearance.system)
                    }
                    if draft.modes.count > 1 {
                        Picker("Editing", selection: $draft.mode) {
                            Text("Light colours").tag(ThemeDraft.Mode.light)
                            Text("Dark colours").tag(ThemeDraft.Mode.dark)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("themeEditor.mode")
                    }
                }
                Section(part.title) {
                    ForEach(part.colors, id: \.self) { key in
                        ColorRow(draft: $draft, key: key)
                    }
                    switch part {
                    case .window:
                        LabeledContent("Film grain") {
                            Slider(value: $draft.grain, in: 0...0.2)
                        }
                    case .card:
                        Toggle("Glass cards", isOn: $draft.glassCards)
                        LabeledContent("Corner radius \(Int(draft.cornerRadius))") {
                            Slider(value: $draft.cornerRadius, in: 0...24, step: 1)
                        }
                    case .text:
                        typefacePicker("Body font", $draft.bodyTypeface)
                    case .heading:
                        typefacePicker("Heading font", $draft.headingTypeface)
                        Text("Headings use the Text colour.").font(.caption).foregroundStyle(.secondary)
                    case .accent, .well:
                        EmptyView()
                    }
                }
                if !draft.warnings.isEmpty {
                    Section {
                        ForEach(draft.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle.fill")
                                .font(.callout)
                                .foregroundStyle(.orange)
                        }
                    } header: {
                        // UI pass 5 Dec: modifiers go on the header (on the Section, its header drew centred).
                        Text("Hard to read")
                            .accessibilityIdentifier("themeEditor.warnings")
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let outcome {
                    Text(outcome).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        .accessibilityIdentifier("themeEditor.outcome")
                }
                Spacer()
                Button("Revert") { draft.revert() }.disabled(!draft.isChanged)
                Button("Save", action: save)
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.isChanged || !draft.problems.isEmpty)
                    .accessibilityIdentifier("themeEditor.save")
            }
            .padding(12)
        }
    }

    private func typefacePicker(_ title: String, _ value: Binding<ThemeTypeface>) -> some View {
        Picker(title, selection: value) {
            ForEach(ThemeTypeface.allCases, id: \.self) { face in
                Text(face.rawValue.capitalized).fontDesign(Font.Design(face)).tag(face)
            }
        }
    }
}

/// One colour: the system colour picker (with opacity) and its hex code, kept in step.
private struct ColorRow: View {
    @Binding var draft: ThemeDraft
    let key: ThemeColorKey
    @State private var hex = ""
    @State private var bad = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(key.title)
                Spacer()
                TextField("Hex", text: $hex, prompt: Text("#RRGGBB"))
                    .labelsHidden()
                    .font(.body.monospaced())
                    .frame(width: 112)
                    .foregroundStyle(bad ? .red : .primary)
                    .onSubmit { bad = !draft.setColor(key, hex: hex) }
                    .accessibilityIdentifier("themeEditor.hex.\(key.rawValue)")
                ColorPicker(key.title, selection: color, supportsOpacity: true).labelsHidden()
            }
            Text(key.help).font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { hex = draft.hex(key) }
        .onChange(of: draft.hex(key)) { _, new in
            hex = new
            bad = false
        }
    }

    private var color: Binding<CGColor> {
        Binding {
            let c = draft.color(key)
            return CGColor(srgbRed: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
        } set: { cg in
            guard let ns = NSColor(cgColor: cg)?.usingColorSpace(.sRGB) else { return }
            draft.setColor(
                key,
                ThemeColor(
                    red: Double(ns.redComponent),
                    green: Double(ns.greenComponent),
                    blue: Double(ns.blueComponent),
                    alpha: Double(ns.alphaComponent)
                )
            )
        }
    }
}
