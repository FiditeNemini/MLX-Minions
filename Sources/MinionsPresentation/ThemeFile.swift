import Foundation

/// The theme file format: one JSON file per theme, like a small CSS file of named colours.
/// Built-ins live in `themes/*.json` (embedded by `swift run minions themes`); the user's own go
/// in the Themes folder of the data folder and load on Reload.
///
/// ```json
/// {
///   "format": 1,
///   "id": "moss",
///   "name": "Moss",
///   "blurb": "Fresh greens on soft paper; follows light and dark.",
///   "appearance": "system",
///   "fonts": { "heading": "serif", "body": "standard" },
///   "cornerRadius": 8,
///   "light": { "canvas": "#F6F7F2", "surface": "#FFFFFF", "stroke": "#E4E7DF",
///              "well": "#ECEFE6", "text": "#26332A", "accent": "#4F6F44",
///              "glowA": "#E2EDBF80", "glowB": "#FFFFFF00", "grain": 0, "glassCards": false },
///   "dark":  { … the same keys … }
/// }
/// ```
///
/// Colours are `#RRGGBB` or `#RRGGBBAA`. `appearance` is `light` (needs `light`), `dark` (needs
/// `dark`) or `system` (needs both, follows macOS). Optional: `blurb`, `fonts` (`standard`,
/// `serif`, `rounded`, `monospaced`), `cornerRadius` (0–24, default 8), and per palette `glowA`,
/// `glowB` (default none), `grain` (0–0.2), `glassCards`. Unknown keys are refused, so a typo
/// is reported instead of silently ignored.
public enum ThemeFile {
    public static let format = 1
    public static let maxBytes = 64 * 1024

    public struct Problem: Error, Equatable, Sendable, CustomStringConvertible {
        public var message: String
        public init(_ message: String) { self.message = message }
        public var description: String { message }
    }

    static let topKeys: Set<String> = [
        "format", "id", "name", "blurb", "appearance", "fonts", "cornerRadius", "light", "dark",
    ]
    static let paletteKeys: Set<String> = [
        "canvas", "surface", "stroke", "well", "text", "accent", "glowA", "glowB", "grain", "glassCards",
    ]
    static let requiredColors = ["canvas", "surface", "stroke", "well", "text", "accent"]

    /// Reads one theme file. Legibility problems become `warnings`, not errors.
    public static func decode(_ data: Data, source: ThemeSource) throws(Problem) -> ThemeSpec {
        guard data.count <= maxBytes else { throw Problem("the file is over 64 KiB") }
        let any: Any
        do { any = try JSONSerialization.jsonObject(with: data) } catch {
            throw Problem("not valid JSON (\(error.localizedDescription))")
        }
        guard let root = any as? [String: Any] else { throw Problem("the file must hold one JSON object") }
        try refuseUnknown(root, allowed: topKeys, in: "the theme")

        guard let format = root["format"] as? Int, format == Self.format else {
            throw Problem("\"format\" must be \(Self.format)")
        }
        guard let rawID = root["id"] as? String, ThemeID.isValid(rawID) else {
            throw Problem("\"id\" must be 1–40 lower-case letters, digits or dashes")
        }
        guard rawID != ThemeID.native.rawValue else {
            throw Problem("\"native\" is reserved for the system look")
        }
        guard let name = (root["name"] as? String)?.trimmingCharacters(in: .whitespaces),
            (1...40).contains(name.count)
        else { throw Problem("\"name\" must be 1–40 characters") }
        let blurb = try string(root["blurb"], "blurb", max: 200) ?? ""
        guard let rawAppearance = root["appearance"] as? String,
            let appearance = ThemeAppearance(rawValue: rawAppearance)
        else { throw Problem("\"appearance\" must be light, dark or system") }

        var heading = ThemeTypeface.standard
        var body = ThemeTypeface.standard
        if let fontsAny = root["fonts"] {
            guard let fonts = fontsAny as? [String: Any] else { throw Problem("\"fonts\" must be an object") }
            try refuseUnknown(fonts, allowed: ["heading", "body"], in: "\"fonts\"")
            heading = try typeface(fonts["heading"], "fonts.heading") ?? .standard
            body = try typeface(fonts["body"], "fonts.body") ?? .standard
        }
        var radius = 8.0
        if let r = root["cornerRadius"] {
            guard let number = r as? NSNumber, !isBool(number), (0...24).contains(number.doubleValue) else {
                throw Problem("\"cornerRadius\" must be a number from 0 to 24")
            }
            radius = number.doubleValue
        }

        var light: ThemePalette?
        var dark: ThemePalette?
        if let any = root["light"] { light = try palette(any, "light") }
        if let any = root["dark"] { dark = try palette(any, "dark") }
        switch appearance {
        case .light where light == nil: throw Problem("a light theme needs a \"light\" palette")
        case .dark where dark == nil: throw Problem("a dark theme needs a \"dark\" palette")
        case .system where light == nil || dark == nil:
            throw Problem("a system theme needs both \"light\" and \"dark\" palettes")
        default: break
        }

        var warnings: [String] = []
        if appearance != .dark, let light { warnings += ThemeLegibility.problems(light, dark: false) }
        if appearance != .light, let dark { warnings += ThemeLegibility.problems(dark, dark: true) }
        return ThemeSpec(
            id: ThemeID(rawValue: rawID),
            name: name,
            blurb: blurb,
            appearance: appearance,
            palette: appearance == .dark ? nil : light,
            darkPalette: appearance == .light ? nil : dark,
            headingTypeface: heading,
            bodyTypeface: body,
            cornerRadius: radius,
            source: source,
            warnings: warnings
        )
    }

    /// Writes a theme in the file format (sorted keys, two-space indent): Duplicate and, later,
    /// the theme editor save through this, and `decode` reads it back unchanged.
    public static func encode(_ spec: ThemeSpec) -> Data {
        var root: [String: Any] = [
            "format": format,
            "id": spec.id.rawValue,
            "name": spec.name,
            "blurb": spec.blurb,
            "appearance": spec.appearance.rawValue,
            "fonts": ["heading": spec.headingTypeface.rawValue, "body": spec.bodyTypeface.rawValue],
            "cornerRadius": spec.cornerRadius,
        ]
        if let p = spec.palette { root["light"] = object(p) }
        if let p = spec.darkPalette { root["dark"] = object(p) }
        let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .prettyPrinted])
        return (data ?? Data()) + Data("\n".utf8)
    }

    // MARK: Parts

    private static func object(_ p: ThemePalette) -> [String: Any] {
        [
            "canvas": p.canvas.hex, "surface": p.surface.hex, "stroke": p.stroke.hex, "well": p.well.hex,
            "text": p.text.hex, "accent": p.accent.hex, "glowA": p.glowA.hex, "glowB": p.glowB.hex,
            "grain": p.grain, "glassCards": p.glassCards,
        ]
    }

    private static func palette(_ any: Any, _ name: String) throws(Problem) -> ThemePalette {
        guard let dict = any as? [String: Any] else { throw Problem("\"\(name)\" must be an object") }
        try refuseUnknown(dict, allowed: paletteKeys, in: "\"\(name)\"")
        var colors: [String: ThemeColor] = [:]
        for key in paletteKeys where !["grain", "glassCards"].contains(key) {
            guard let value = dict[key] else {
                if requiredColors.contains(key) { throw Problem("\"\(name)\" needs \"\(key)\"") }
                continue
            }
            guard let text = value as? String, let color = ThemeColor(css: text) else {
                throw Problem("\(name).\(key) must be a colour like #RRGGBB or #RRGGBBAA")
            }
            colors[key] = color
        }
        var grain = 0.0
        if let g = dict["grain"] {
            guard let number = g as? NSNumber, !isBool(number), (0...0.2).contains(number.doubleValue) else {
                throw Problem("\(name).grain must be a number from 0 to 0.2")
            }
            grain = number.doubleValue
        }
        var glass = false
        if let g = dict["glassCards"] {
            guard let number = g as? NSNumber, isBool(number) else {
                throw Problem("\(name).glassCards must be true or false")
            }
            glass = number.boolValue
        }
        let none = ThemeColor(red: 0, green: 0, blue: 0, alpha: 0)
        return ThemePalette(
            canvas: colors["canvas"]!,
            glowA: colors["glowA"] ?? none,
            glowB: colors["glowB"] ?? none,
            surface: colors["surface"]!,
            stroke: colors["stroke"]!,
            well: colors["well"]!,
            text: colors["text"]!,
            accent: colors["accent"]!,
            grain: grain,
            glassCards: glass
        )
    }

    private static func refuseUnknown(_ dict: [String: Any], allowed: Set<String>, in place: String)
        throws(Problem)
    {
        if let unknown = dict.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw Problem("\(place) has an unknown key \"\(unknown)\"")
        }
    }

    private static func string(_ any: Any?, _ key: String, max: Int) throws(Problem) -> String? {
        guard let any else { return nil }
        guard let text = any as? String, text.count <= max else {
            throw Problem("\"\(key)\" must be text of at most \(max) characters")
        }
        return text
    }

    private static func typeface(_ any: Any?, _ key: String) throws(Problem) -> ThemeTypeface? {
        guard let any else { return nil }
        guard let text = any as? String, let face = ThemeTypeface(rawValue: text) else {
            throw Problem("\"\(key)\" must be standard, serif, rounded or monospaced")
        }
        return face
    }

    private static func isBool(_ number: NSNumber) -> Bool { CFGetTypeID(number) == CFBooleanGetTypeID() }
}

/// Every theme the app can show: Native, the built-ins, and the user's own files. A file that
/// can't be read is skipped and listed in `problems` with its name and why.
public struct ThemeCatalog: Sendable, Equatable {
    public struct LoadProblem: Sendable, Equatable {
        public var fileName: String
        public var message: String
    }

    public static let maxUserFiles = 200

    public private(set) var themes: [ThemeSpec]
    public private(set) var problems: [LoadProblem]

    /// Native, then the built-ins (in `BuiltInThemes.files` order), then user themes by name.
    /// A user file whose id is taken (by Native, a built-in or another file) is skipped.
    public init(
        builtIn: [(name: String, json: String)] = BuiltInThemes.files,
        userFiles: [(name: String, data: Data)] = []
    ) {
        var themes = [ThemeSpec.native]
        var problems: [LoadProblem] = []
        for file in builtIn {
            do {
                themes.append(try ThemeFile.decode(Data(file.json.utf8), source: .builtIn))
            } catch {
                problems.append(LoadProblem(fileName: file.name, message: error.message))
            }
        }
        var user: [ThemeSpec] = []
        for file in userFiles.prefix(Self.maxUserFiles).sorted(by: { $0.name < $1.name }) {
            do {
                let spec = try ThemeFile.decode(file.data, source: .user(fileName: file.name))
                if themes.contains(where: { $0.id == spec.id }) || user.contains(where: { $0.id == spec.id })
                {
                    problems.append(
                        LoadProblem(
                            fileName: file.name,
                            message: "the id \"\(spec.id.rawValue)\" is already used"
                        )
                    )
                } else {
                    user.append(spec)
                }
            } catch {
                problems.append(LoadProblem(fileName: file.name, message: error.message))
            }
        }
        self.themes =
            themes + user.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        self.problems = problems
    }

    /// Reads `*.json` in `folder` (not recursive; links and files over the size limit skipped).
    public static func load(userFolder folder: URL?) -> ThemeCatalog {
        guard let folder,
            let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        else { return ThemeCatalog() }
        var files: [(name: String, data: Data)] = []
        var problems: [LoadProblem] = []
        for name in names.sorted() where name.lowercased().hasSuffix(".json") {
            let url = folder.appendingPathComponent(name)
            let values = try? url.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
            ])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else {
                problems.append(LoadProblem(fileName: name, message: "not a regular file"))
                continue
            }
            guard (values?.fileSize ?? 0) <= ThemeFile.maxBytes, let data = try? Data(contentsOf: url) else {
                problems.append(LoadProblem(fileName: name, message: "the file is over 64 KiB or unreadable"))
                continue
            }
            files.append((name, data))
        }
        var catalog = ThemeCatalog(userFiles: files)
        catalog.problems = problems + catalog.problems
        return catalog
    }

    /// The theme, or Native when it no longer exists (a deleted user file, a renamed built-in).
    public func spec(_ id: ThemeID) -> ThemeSpec { themes.first { $0.id == id } ?? .native }

    /// A copy of `spec` to edit: a fresh id and name, written as a user file. Native copies as a
    /// light/dark pair close to the system look, so it has colours to edit.
    public func duplicate(_ spec: ThemeSpec) -> (fileName: String, data: Data) {
        var copy = spec.isNative ? Self.nativeStarter : spec
        let base = String(copy.id.rawValue.prefix(33))
        var n = 1
        var id = ThemeID(rawValue: "\(base)-copy")
        while themes.contains(where: { $0.id == id }) {
            n += 1
            id = ThemeID(rawValue: "\(base)-copy\(n)")
        }
        copy.id = id
        copy.name = String((spec.name + (n == 1 ? " Copy" : " Copy \(n)")).prefix(40))
        copy.source = .user(fileName: id.rawValue + ".json")
        return (id.rawValue + ".json", ThemeFile.encode(copy))
    }

    /// Close to the system look, with colours: what a copy of Native (or a missing palette) starts from.
    public static let nativeStarter: ThemeSpec = {
        func c(_ hex: String) -> ThemeColor { ThemeColor(css: hex)! }
        let none = c("#00000000")
        return ThemeSpec(
            id: "native",
            name: "Native",
            blurb: "Close to the macOS look, with colours to change.",
            appearance: .system,
            palette: ThemePalette(
                canvas: c("#F5F5F7"),
                glowA: none,
                glowB: none,
                surface: c("#FFFFFF"),
                stroke: c("#D2D2D7"),
                well: c("#E8E8ED"),
                text: c("#1D1D1F"),
                accent: c("#0064D1")
            ),
            darkPalette: ThemePalette(
                canvas: c("#1E1E1E"),
                glowA: none,
                glowB: none,
                surface: c("#2A2A2C"),
                stroke: c("#3A3A3C"),
                well: c("#161617"),
                text: c("#F5F5F7"),
                accent: c("#0A84FF")
            )
        )
    }()
}

/// Embeds `themes/*.json` as `BuiltInThemes.files` (`Sources/MinionsPresentation/BuiltInThemes.swift`),
/// so the app needs no resource bundle at run time. Run `swift run minions themes` after adding or
/// editing a built-in theme; `--check` (in validate.sh) fails when the embedded copy is stale.
public enum ThemeEmbedding {
    public static let folder = "themes"
    public static let output = "Sources/MinionsPresentation/BuiltInThemes.swift"

    public static func regenerate(root: URL, check: Bool) throws -> String {
        let dir = root.appendingPathComponent(folder)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".json") }.sorted()
        var entries: [String] = []
        for name in names {
            let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
            // Every built-in must read cleanly and pass the legibility checks.
            let spec: ThemeSpec
            do { spec = try ThemeFile.decode(Data(text.utf8), source: .builtIn) } catch {
                throw ThemeFile.Problem("\(name): \(error.message)")
            }
            guard spec.warnings.isEmpty else {
                throw ThemeFile.Problem("\(name): \(spec.warnings.joined(separator: "; "))")
            }
            guard name == spec.id.rawValue + ".json" else {
                throw ThemeFile.Problem("\(name): the file name must be the id (\(spec.id.rawValue).json)")
            }
            entries.append(
                "        (\"\(name)\", ##\"\"\"\n\(text.hasSuffix("\n") ? String(text.dropLast()) : text)\n\"\"\"##),"
            )
        }
        let source = """
            // swift-format-ignore-file
            // Generated by `swift run minions themes` from themes/*.json — edit those files, not this one.

            enum BuiltInThemesSource {
                static let files: [(name: String, json: String)] = [
            \(entries.joined(separator: "\n"))
                ]
            }

            """
        let url = root.appendingPathComponent(output)
        if check {
            guard (try? String(contentsOf: url, encoding: .utf8)) == source else {
                throw ThemeFile.Problem("\(output) is stale: run `swift run minions themes`")
            }
            return "built-in themes up to date (\(names.count) files)"
        }
        try source.write(to: url, atomically: true, encoding: .utf8)
        return "wrote \(output) (\(names.count) themes)"
    }
}

/// The themes shipped in the app (`themes/*.json`, embedded by `ThemeEmbedding`).
public enum BuiltInThemes {
    public static var files: [(name: String, json: String)] { BuiltInThemesSource.files }
}
