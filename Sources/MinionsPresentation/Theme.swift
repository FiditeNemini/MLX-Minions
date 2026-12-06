import Foundation

/// A theme's id: lower-case letters, digits and dashes (1–40), the file name of its JSON.
/// Stored in settings by raw value. Themes are data (`ThemeFile`, `ThemeCatalog`), so the set
/// is open: built-ins from `themes/*.json`, plus the user's own Themes folder.
public struct ThemeID: RawRepresentable, Hashable, Sendable, Codable, Identifiable,
    ExpressibleByStringLiteral
{
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }
    public var id: String { rawValue }

    /// Stock macOS: system colours, system accent, follows light/dark. Defined in code.
    public static let native: ThemeID = "native"
    public static let `default`: ThemeID = .native

    /// A persisted value, or the default when missing or malformed. Whether the theme still
    /// exists is the catalog's call (`ThemeCatalog.spec(_:)` falls back to Native).
    public init(storedValue: String?) {
        guard let value = storedValue, Self.isValid(value) else {
            self = .default
            return
        }
        self.init(rawValue: value)
    }

    public static func isValid(_ value: String) -> Bool {
        (1...40).contains(value.count)
            && value.unicodeScalars.allSatisfy {
                ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-"
            }
            && !value.hasPrefix("-") && !value.hasSuffix("-")
    }
}

/// An sRGB colour as plain data, with the WCAG 2.x luminance / contrast maths.
public struct ThemeColor: Sendable, Equatable, Hashable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// `#RRGGBB` or `RRGGBB`; `nil` for anything else.
    public init?(hex: String, alpha: Double = 1) {
        let digits = hex.hasPrefix("#") ? hex.dropFirst() : Substring(hex)
        guard digits.count == 6, let v = UInt32(digits, radix: 16) else { return nil }
        self.init(
            red: Double((v >> 16) & 0xFF) / 255,
            green: Double((v >> 8) & 0xFF) / 255,
            blue: Double(v & 0xFF) / 255,
            alpha: alpha
        )
    }

    /// `#RRGGBB`, or `#RRGGBBAA` when not opaque — the form theme files use (CSS-style).
    public var hex: String {
        func byte(_ v: Double) -> String { String(format: "%02X", Int((min(max(v, 0), 1) * 255).rounded())) }
        return "#" + byte(red) + byte(green) + byte(blue) + (alpha < 1 ? byte(alpha) : "")
    }

    /// `#RRGGBB` or `#RRGGBBAA` (the theme file form); nil for anything else.
    public init?(css: String) {
        let digits = css.hasPrefix("#") ? String(css.dropFirst()) : ""
        guard digits.count == 6 || digits.count == 8, digits.allSatisfy(\.isHexDigit),
            let base = ThemeColor(hex: String(digits.prefix(6)))
        else { return nil }
        let alpha = digits.count == 8 ? Double(UInt8(digits.suffix(2), radix: 16)!) / 255 : 1
        self = base.opacity(alpha)
    }

    /// WCAG relative luminance (0 = black, 1 = white). Ignores alpha.
    public var relativeLuminance: Double {
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG contrast ratio, 1…21.
    public static func contrast(_ a: ThemeColor, _ b: ThemeColor) -> Double {
        let (la, lb) = (a.relativeLuminance, b.relativeLuminance)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    public func opacity(_ alpha: Double) -> ThemeColor {
        ThemeColor(red: red, green: green, blue: blue, alpha: alpha)
    }
}

/// Which system appearance a theme runs under.
public enum ThemeAppearance: String, Sendable, CaseIterable {
    case system, light, dark
}

/// Typeface family for headings / body (maps to SwiftUI `Font.Design`).
public enum ThemeTypeface: String, Sendable, CaseIterable {
    case standard, serif, rounded, monospaced
}

/// A custom theme's colour tokens. Opaque colours are the ones the legibility tests check.
public struct ThemePalette: Sendable, Equatable {
    /// Window background.
    public var canvas: ThemeColor
    /// Soft light sources painted over the canvas (top-leading, bottom-trailing).
    public var glowA: ThemeColor
    public var glowB: ThemeColor
    /// Card (group box) fill and hairline.
    public var surface: ThemeColor
    public var stroke: ThemeColor
    /// Image wells (preview / canvas areas) — darker or lighter than a card.
    public var well: ThemeColor
    /// Primary text; secondary/tertiary derive from it.
    public var text: ThemeColor
    public var accent: ThemeColor
    /// Film-grain overlay strength (0 = none).
    public var grain: Double
    /// Cards are translucent glass over the glows rather than solid.
    public var glassCards: Bool

    public init(
        canvas: ThemeColor,
        glowA: ThemeColor,
        glowB: ThemeColor,
        surface: ThemeColor,
        stroke: ThemeColor,
        well: ThemeColor,
        text: ThemeColor,
        accent: ThemeColor,
        grain: Double = 0,
        glassCards: Bool = false
    ) {
        self.canvas = canvas
        self.glowA = glowA
        self.glowB = glowB
        self.surface = surface
        self.stroke = stroke
        self.well = well
        self.text = text
        self.accent = accent
        self.grain = grain
        self.glassCards = glassCards
    }
}

/// Where a theme came from: shipped in the app, or a file in the user's Themes folder.
public enum ThemeSource: Sendable, Equatable {
    case builtIn
    case user(fileName: String)

    public var isBuiltIn: Bool { self == .builtIn }
}

/// Everything that defines a theme: identity, appearance, palettes, type, and shape.
public struct ThemeSpec: Sendable, Equatable, Identifiable {
    public var id: ThemeID
    public var name: String
    public var blurb: String
    /// `.system` with both palettes follows macOS light/dark; `.light` / `.dark` force one.
    public var appearance: ThemeAppearance
    /// The light palette (or the only one of a `.light` theme). `nil` with no dark palette is
    /// the native look (system colours and accent).
    public var palette: ThemePalette?
    /// The dark palette (the only one of a `.dark` theme).
    public var darkPalette: ThemePalette?
    public var headingTypeface: ThemeTypeface
    public var bodyTypeface: ThemeTypeface
    public var cornerRadius: Double
    public var source: ThemeSource
    /// Legibility problems (`ThemeLegibility`). Built-ins have none (tested); a user theme with
    /// some still loads and says so in Settings.
    public var warnings: [String]

    public init(
        id: ThemeID,
        name: String,
        blurb: String,
        appearance: ThemeAppearance,
        palette: ThemePalette?,
        darkPalette: ThemePalette? = nil,
        headingTypeface: ThemeTypeface = .standard,
        bodyTypeface: ThemeTypeface = .standard,
        cornerRadius: Double = 8,
        source: ThemeSource = .builtIn,
        warnings: [String] = []
    ) {
        self.id = id
        self.name = name
        self.blurb = blurb
        self.appearance = appearance
        self.palette = palette
        self.darkPalette = darkPalette
        self.headingTypeface = headingTypeface
        self.bodyTypeface = bodyTypeface
        self.cornerRadius = cornerRadius
        self.source = source
        self.warnings = warnings
    }

    public var isNative: Bool { palette == nil && darkPalette == nil }

    /// The palette to draw with: `dark` is whether the window is in dark mode now (it is forced
    /// for `.light` / `.dark` themes). `nil` = native.
    public func palette(dark: Bool) -> ThemePalette? {
        switch appearance {
        case .light: palette ?? darkPalette
        case .dark: darkPalette ?? palette
        case .system: dark ? (darkPalette ?? palette) : (palette ?? darkPalette)
        }
    }

    public static let native = ThemeSpec(
        id: .native,
        name: "Native",
        blurb: "Stock macOS — system colours, follows light and dark.",
        appearance: .system,
        palette: nil
    )
}

/// The WCAG checks every built-in theme passes (ThemeTests) and user themes are warned about.
public enum ThemeLegibility {
    public static func problems(_ p: ThemePalette, dark: Bool) -> [String] {
        var out: [String] = []
        let white = ThemeColor(red: 1, green: 1, blue: 1)
        func check(_ ratio: Double, _ floor: Double, _ what: String) {
            if ratio < floor {
                out.append("\(what): contrast \(String(format: "%.1f", ratio)):1, needs \(floor):1")
            }
        }
        let mode = dark ? "dark" : "light"
        // Body text: WCAG AA (4.5:1) on both the window canvas and the cards.
        check(ThemeColor.contrast(p.text, p.canvas), 4.5, "\(mode) text on canvas")
        check(ThemeColor.contrast(p.text, p.surface), 4.5, "\(mode) text on surface")
        // macOS draws pickers, bordered buttons and links with their label in the tint, so the
        // accent is text too: AA on cards and canvas.
        check(ThemeColor.contrast(p.accent, p.surface), 4.5, "\(mode) accent on surface")
        check(ThemeColor.contrast(p.accent, p.canvas), 4.5, "\(mode) accent on canvas")
        // Prominent buttons draw a white label on the accent: AA in light; in dark both can't hold
        // at once, so macOS's own dark-mode blue (#0A84FF, 3.65:1) is the floor.
        check(ThemeColor.contrast(white, p.accent), dark ? 3.65 : 4.5, "\(mode) white label on accent")
        // A dark canvas needs dark mode (system controls draw light-on-dark), and vice versa.
        let darkCanvas = p.canvas.relativeLuminance < 0.18
        if darkCanvas != dark {
            out.append("the \(mode) palette's canvas is too \(dark ? "light" : "dark") for \(mode) mode")
        }
        return out
    }
}
