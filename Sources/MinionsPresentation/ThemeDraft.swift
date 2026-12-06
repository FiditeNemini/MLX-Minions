import Foundation

// theme-editor: the logic behind the Theme Editor window. The window draws a mock of the app
// from `spec`; clicking a part selects a `ThemePart`, whose values the inspector edits here.

/// A colour token of a palette, by its theme-file key.
public enum ThemeColorKey: String, CaseIterable, Sendable {
    case canvas, glowA, glowB, surface, stroke, well, text, accent

    public var title: String {
        switch self {
        case .canvas: "Background"
        case .glowA: "Glow, top left"
        case .glowB: "Glow, bottom right"
        case .surface: "Card"
        case .stroke: "Card outline"
        case .well: "Sunken area"
        case .text: "Text"
        case .accent: "Accent"
        }
    }

    public var help: String {
        switch self {
        case .canvas: "The window background."
        case .glowA, .glowB:
            "A soft light over the background; set its opacity low (the last two hex digits)."
        case .surface: "Cards and grouped panels."
        case .stroke: "The hairline around cards."
        case .well: "Sunken areas such as previews."
        case .text: "Body text; keep it at 4.5:1 or more against the background and cards."
        case .accent: "Buttons, links and selection; readable as text and under a white label."
        }
    }

    func get(_ p: ThemePalette) -> ThemeColor {
        switch self {
        case .canvas: p.canvas
        case .glowA: p.glowA
        case .glowB: p.glowB
        case .surface: p.surface
        case .stroke: p.stroke
        case .well: p.well
        case .text: p.text
        case .accent: p.accent
        }
    }

    func set(_ c: ThemeColor, in p: inout ThemePalette) {
        switch self {
        case .canvas: p.canvas = c
        case .glowA: p.glowA = c
        case .glowB: p.glowB = c
        case .surface: p.surface = c
        case .stroke: p.stroke = c
        case .well: p.well = c
        case .text: p.text = c
        case .accent: p.accent = c
        }
    }
}

/// A part of the mock layout you can click in the editor.
public enum ThemePart: String, CaseIterable, Identifiable, Sendable {
    case window, card, text, heading, accent, well

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .window: "Window"
        case .card: "Cards"
        case .text: "Text"
        case .heading: "Headings"
        case .accent: "Accent"
        case .well: "Sunken areas"
        }
    }

    /// The colours this part edits (headings use the text colour and edit their font only).
    public var colors: [ThemeColorKey] {
        switch self {
        case .window: [.canvas, .glowA, .glowB]
        case .card: [.surface, .stroke]
        case .text: [.text]
        case .heading: []
        case .accent: [.accent]
        case .well: [.well]
        }
    }
}

public struct ThemeDraft: Equatable, Sendable {
    public enum Mode: String, CaseIterable, Sendable { case light, dark }

    public private(set) var spec: ThemeSpec
    public let original: ThemeSpec
    /// Which palette the colour edits go to (system themes have both).
    public var mode: Mode

    public init(_ spec: ThemeSpec) {
        // Native has no colours: start from the close-to-native pair, so there is something to edit.
        let start = spec.isNative ? ThemeCatalog.nativeStarter : spec
        self.spec = start
        original = start
        mode = start.appearance == .dark ? .dark : .light
    }

    public var modes: [Mode] {
        switch spec.appearance {
        case .light: [.light]
        case .dark: [.dark]
        case .system: [.light, .dark]
        }
    }

    public var isChanged: Bool { spec != original }

    public mutating func revert() {
        spec = original
        if !modes.contains(mode) { mode = modes[0] }
    }

    // MARK: Details

    public var name: String {
        get { spec.name }
        set { spec.name = String(newValue.prefix(40)) }
    }

    public var blurb: String {
        get { spec.blurb }
        set { spec.blurb = String(newValue.prefix(200)) }
    }

    /// Switching to `.system` copies the existing palette into the missing mode; switching to
    /// one mode keeps that mode's palette.
    public var appearance: ThemeAppearance {
        get { spec.appearance }
        set {
            let light = spec.palette ?? spec.darkPalette
            let dark = spec.darkPalette ?? spec.palette
            spec.appearance = newValue
            switch newValue {
            case .light: (spec.palette, spec.darkPalette) = (light, nil)
            case .dark: (spec.palette, spec.darkPalette) = (nil, dark)
            case .system: (spec.palette, spec.darkPalette) = (light, dark)
            }
            if !modes.contains(mode) { mode = modes[0] }
        }
    }

    public var headingTypeface: ThemeTypeface {
        get { spec.headingTypeface }
        set { spec.headingTypeface = newValue }
    }

    public var bodyTypeface: ThemeTypeface {
        get { spec.bodyTypeface }
        set { spec.bodyTypeface = newValue }
    }

    public var cornerRadius: Double {
        get { spec.cornerRadius }
        set { spec.cornerRadius = min(max(newValue.rounded(), 0), 24) }
    }

    // MARK: The palette being edited

    public var palette: ThemePalette {
        get { (mode == .dark ? spec.darkPalette : spec.palette) ?? ThemeCatalog.nativeStarter.palette! }
        set {
            if mode == .dark { spec.darkPalette = newValue } else { spec.palette = newValue }
        }
    }

    public func color(_ key: ThemeColorKey) -> ThemeColor { key.get(palette) }
    public func hex(_ key: ThemeColorKey) -> String { color(key).hex }

    public mutating func setColor(_ key: ThemeColorKey, _ color: ThemeColor) {
        var p = palette
        key.set(color, in: &p)
        palette = p
    }

    /// From a `#RRGGBB` / `#RRGGBBAA` field; false (and nothing changed) when it doesn't parse.
    @discardableResult
    public mutating func setColor(_ key: ThemeColorKey, hex: String) -> Bool {
        guard let color = ThemeColor(css: hex.trimmingCharacters(in: .whitespaces).uppercased()) else {
            return false
        }
        setColor(key, color)
        return true
    }

    public var grain: Double {
        get { palette.grain }
        set { palette.grain = min(max(newValue, 0), 0.2) }
    }

    public var glassCards: Bool {
        get { palette.glassCards }
        set { palette.glassCards = newValue }
    }

    // MARK: Checks and saving

    /// Contrast problems in every mode the theme has (shown live; saving is still allowed).
    public var warnings: [String] {
        var out: [String] = []
        if spec.appearance != .dark, let p = spec.palette { out += ThemeLegibility.problems(p, dark: false) }
        if spec.appearance != .light, let p = spec.darkPalette {
            out += ThemeLegibility.problems(p, dark: true)
        }
        return out
    }

    /// What stops a save.
    public var problems: [String] {
        spec.name.trimmingCharacters(in: .whitespaces).isEmpty ? ["Give the theme a name."] : []
    }

    /// The theme file to write (`ThemeFile.encode`), with the name trimmed.
    public var fileData: Data {
        var out = spec
        out.name = out.name.trimmingCharacters(in: .whitespaces)
        return ThemeFile.encode(out)
    }
}
