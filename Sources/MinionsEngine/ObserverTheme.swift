import Foundation

/// p7-themes (OB-002): a colour theme a viewer can pick on the observer page, with the mode
/// (Auto, Light, Dark) beside it. The app passes its own built-in themes; the engine only checks
/// and renders them. Every value reaches a stylesheet or the page, so only simple ids, one-line
/// names and strict hex colours are accepted (`isValid`); anything else is left out.
public struct ObserverTheme: Codable, Hashable, Sendable {
    public struct Palette: Codable, Hashable, Sendable {
        public var canvas: String
        public var surface: String
        public var stroke: String
        public var text: String
        public var accent: String

        public init(canvas: String, surface: String, stroke: String, text: String, accent: String) {
            self.canvas = canvas
            self.surface = surface
            self.stroke = stroke
            self.text = text
            self.accent = accent
        }

        var colours: [String] { [canvas, surface, stroke, text, accent] }
    }

    public var id: String
    public var name: String
    public var light: Palette?
    public var dark: Palette?

    public init(id: String, name: String, light: Palette?, dark: Palette?) {
        self.id = id
        self.name = name
        self.light = light
        self.dark = dark
    }

    /// The page's own colours, used when the app passes no theme.
    public static let standard = ObserverTheme(
        id: "standard",
        name: "Standard",
        light: Palette(
            canvas: "#F6F6F4",
            surface: "#FFFFFF",
            stroke: "#DDDDDD",
            text: "#222222",
            accent: "#2F6FDF"
        ),
        dark: Palette(
            canvas: "#1D1E20",
            surface: "#2A2B2E",
            stroke: "#3A3B3F",
            text: "#EEEEEE",
            accent: "#4A81ED"
        )
    )

    public var isValid: Bool {
        guard (1...40).contains(id.count),
            id.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }),
            !name.isEmpty, name.count <= 60,
            !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
            light != nil || dark != nil
        else { return false }
        return ([light, dark].compactMap { $0 }.flatMap(\.colours)).allSatisfy(Self.isHex)
    }

    /// `#RRGGBB` or `#RRGGBBAA`.
    static func isHex(_ value: String) -> Bool {
        let digits = value.dropFirst()
        return value.first == "#" && (digits.count == 6 || digits.count == 8)
            && digits.allSatisfy { $0.isHexDigit && $0.isASCII }
    }
}
