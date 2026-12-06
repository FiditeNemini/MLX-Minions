import Foundation
import MinionsEngine
import Testing

@testable import MinionsPresentation

/// Themes are data (JSON files, `ThemeFile`), so their legibility is testable: every built-in
/// meets WCAG AA for body text, keeps its accent readable as text, and keeps the white label on a
/// prominent button readable, in each mode it has. User themes are read strictly and warned about.
@Suite struct ThemeTests {
    let catalog = ThemeCatalog()

    @Test func hexParsesAndRelativeLuminanceMatchesWCAG() throws {
        let white = try #require(ThemeColor(hex: "#FFFFFF"))
        let black = try #require(ThemeColor(hex: "000000"))
        #expect(white.relativeLuminance == 1)
        #expect(black.relativeLuminance == 0)
        #expect(abs(ThemeColor.contrast(white, black) - 21) < 1e-9)
        #expect(ThemeColor(hex: "#12345") == nil)
        #expect(ThemeColor(hex: "#GG0000") == nil)
    }

    @Test func cssColoursRoundTrip() throws {
        let c = try #require(ThemeColor(css: "#E3581C24"))
        #expect(abs(c.alpha - 0x24 / 255.0) < 1e-9)
        #expect(c.hex == "#E3581C24")
        #expect(ThemeColor(css: "#E3581C")?.hex == "#E3581C")
        #expect(ThemeColor(css: "E3581C") == nil)
        #expect(ThemeColor(css: "#E3581") == nil)
        #expect(ThemeColor(css: "#E3581C2") == nil)
    }

    @Test func tenThemesShipWithNativeFirstAndUniqueNames() {
        let themes = catalog.themes
        #expect(themes.count == 10)
        #expect(themes.first?.id == .native)
        #expect(catalog.problems.isEmpty)
        #expect(Set(themes.map(\.name)).count == themes.count)
        #expect(Set(themes.map(\.id)).count == themes.count)
        #expect(themes.allSatisfy { !$0.blurb.isEmpty && $0.source.isBuiltIn })
    }

    @Test func nativeIsTheDefaultAndDefersToTheSystem() {
        #expect(ThemeID.default == .native)
        let native = catalog.spec(.native)
        #expect(native.appearance == .system)
        #expect(native.isNative)
        #expect(native.palette(dark: true) == nil)
    }

    @Test func everyBuiltInIsLegibleInEachModeItHas() {
        for spec in catalog.themes where !spec.isNative {
            #expect(spec.warnings.isEmpty, "\(spec.name): \(spec.warnings)")
            if spec.appearance != .dark, let p = spec.palette {
                #expect(ThemeLegibility.problems(p, dark: false).isEmpty, "\(spec.name) light")
            }
            if spec.appearance != .light, let p = spec.darkPalette {
                #expect(ThemeLegibility.problems(p, dark: true).isEmpty, "\(spec.name) dark")
            }
        }
    }

    @Test func darkModeSystemBlueIsTheLabelFloor() {
        // Pins the reference the dark-mode label floor is taken from.
        let blue = ThemeColor(hex: "#0A84FF")!
        #expect(abs(ThemeColor.contrast(ThemeColor(hex: "#FFFFFF")!, blue) - 3.65) < 0.01)
    }

    @Test func aSystemThemeFollowsTheModeAndForcedThemesDoNot() throws {
        let moss = catalog.spec("moss")
        #expect(moss.appearance == .system)
        #expect(try #require(moss.palette(dark: false)).canvas.relativeLuminance > 0.5)
        #expect(try #require(moss.palette(dark: true)).canvas.relativeLuminance < 0.1)
        let darkroom = catalog.spec("darkroom")
        #expect(darkroom.palette(dark: false) == darkroom.palette(dark: true))
    }

    @Test func unknownStoredOrDeletedIDFallsBackToNative() {
        #expect(ThemeID(storedValue: "aurora") == "aurora")
        #expect(ThemeID(storedValue: "Bad ID!") == .native)
        #expect(ThemeID(storedValue: nil) == .native)
        #expect(catalog.spec("neon-2031").id == .native)
    }

    // MARK: Files

    @Test func encodeThenDecodeIsLossless() throws {
        for spec in catalog.themes where !spec.isNative {
            let again = try ThemeFile.decode(ThemeFile.encode(spec), source: .builtIn)
            #expect(again == spec, "\(spec.name)")
        }
    }

    static let minimal = """
        {"format":1,"id":"sea","name":"Sea","appearance":"light",
         "light":{"canvas":"#F4F8FA","surface":"#FFFFFF","stroke":"#D0DCE2","well":"#E6EEF2","text":"#10232C","accent":"#145C86"}}
        """

    @Test func aMinimalFileReadsWithDefaults() throws {
        let spec = try ThemeFile.decode(Data(Self.minimal.utf8), source: .user(fileName: "sea.json"))
        #expect(spec.id == "sea")
        #expect(spec.cornerRadius == 8)
        #expect(spec.headingTypeface == .standard)
        #expect(spec.palette?.glowA.alpha == 0)
        #expect(spec.warnings.isEmpty)
    }

    @Test func mistakesAreReportedNotIgnored() {
        func problem(_ json: String) -> String? {
            do {
                _ = try ThemeFile.decode(Data(json.utf8), source: .builtIn)
                return nil
            } catch { return error.message }
        }
        let base = Self.minimal
        #expect(problem(base.replacingOccurrences(of: "\"appearance\"", with: "\"apperance\"")) != nil)
        #expect(
            problem(base.replacingOccurrences(of: "\"surface\"", with: "\"surfce\""))
                == "\"light\" has an unknown key \"surfce\""
        )
        #expect(
            problem(base.replacingOccurrences(of: "#145C86", with: "blue"))
                == "light.accent must be a colour like #RRGGBB or #RRGGBBAA"
        )
        #expect(
            problem(base.replacingOccurrences(of: "\"light\",", with: "\"system\","))
                == "a system theme needs both \"light\" and \"dark\" palettes"
        )
        #expect(problem(base.replacingOccurrences(of: "\"sea\"", with: "\"native\"")) != nil)
        #expect(problem(base.replacingOccurrences(of: "\"format\":1", with: "\"format\":2")) != nil)
        #expect(problem("[1,2]") == "the file must hold one JSON object")
        #expect(problem("{") != nil)
    }

    @Test func anIllegibleUserThemeLoadsWithWarnings() throws {
        let pale = Self.minimal.replacingOccurrences(of: "#10232C", with: "#C8D0D4")
        let spec = try ThemeFile.decode(Data(pale.utf8), source: .user(fileName: "sea.json"))
        #expect(spec.warnings.contains { $0.hasPrefix("light text on canvas") })
    }

    @Test func userFilesJoinTheCatalogAndClashesAreReported() {
        let clash = Self.minimal.replacingOccurrences(of: "\"sea\"", with: "\"moss\"")
        let catalog = ThemeCatalog(userFiles: [
            ("sea.json", Data(Self.minimal.utf8)),
            ("moss.json", Data(clash.utf8)),
            ("broken.json", Data("{".utf8)),
        ])
        #expect(catalog.themes.count == 11)
        #expect(catalog.spec("sea").source == .user(fileName: "sea.json"))
        #expect(catalog.problems.map(\.fileName).sorted() == ["broken.json", "moss.json"])
        #expect(catalog.spec("moss").source == .builtIn)
    }

    @Test func duplicateMakesAnEditableCopyWithAFreeID() throws {
        let copy = catalog.duplicate(catalog.spec("moss"))
        #expect(copy.fileName == "moss-copy.json")
        let spec = try ThemeFile.decode(copy.data, source: .user(fileName: copy.fileName))
        #expect(spec.name == "Moss Copy")
        #expect(spec.darkPalette == catalog.spec("moss").darkPalette)

        let withCopy = ThemeCatalog(userFiles: [(copy.fileName, copy.data)])
        #expect(withCopy.duplicate(catalog.spec("moss")).fileName == "moss-copy2.json")

        // Native has no colours: its copy starts from a close light/dark pair.
        let native = try ThemeFile.decode(catalog.duplicate(.native).data, source: .builtIn)
        #expect(native.id == "native-copy")
        #expect(native.palette != nil && native.darkPalette != nil)
    }

    @Test func theFolderLoaderSkipsNonJSONAndOversizedFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("themes-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(Self.minimal.utf8).write(to: folder.appendingPathComponent("sea.json"))
        try Data("notes".utf8).write(to: folder.appendingPathComponent("README.txt"))
        try Data(count: ThemeFile.maxBytes + 1).write(to: folder.appendingPathComponent("huge.json"))
        let catalog = ThemeCatalog.load(userFolder: folder)
        #expect(catalog.spec("sea").name == "Sea")
        #expect(catalog.problems.map(\.fileName) == ["huge.json"])
        #expect(ThemeCatalog.load(userFolder: folder.appendingPathComponent("missing")).themes.count == 10)
    }
}

// p7-themes: every built-in theme with colours reaches the observer, valid, with its own colours.
@Suite struct ObserverThemeMappingTests {
    @Test func builtInThemesBecomeObserverThemes() throws {
        let catalog = ThemeCatalog.load(userFolder: nil)
        let offered = catalog.observerThemes
        #expect(offered.first?.id == "standard")
        let coloured = catalog.themes.filter { !$0.isNative }
        #expect(offered.count == coloured.count + 1)
        #expect(offered.allSatisfy { $0.isValid })
        let moss = try #require(offered.first { $0.id == "moss" })
        #expect(moss.dark?.accent == "#67904F" && moss.light?.canvas == "#F6F7F2")
    }
}
