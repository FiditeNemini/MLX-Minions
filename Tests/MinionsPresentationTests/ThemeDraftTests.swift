import Foundation
import Testing

@testable import MinionsPresentation

// theme-editor: the editing logic behind the Theme Editor window. Click a part of the mock
// layout, edit that part's values, see warnings live, save the same JSON the app loads.
@Suite struct ThemeDraftTests {
    let moss = ThemeCatalog().spec("moss")

    @Test func eachPartOfTheLayoutEditsItsOwnValues() {
        #expect(ThemePart.window.colors == [.canvas, .glowA, .glowB])
        #expect(ThemePart.card.colors == [.surface, .stroke])
        #expect(ThemePart.accent.colors == [.accent])
        #expect(ThemePart.allCases.flatMap(\.colors).count == ThemeColorKey.allCases.count)
    }

    @Test func aColourEditChangesOnlyTheModeBeingEdited() throws {
        var draft = ThemeDraft(moss)
        #expect(draft.modes == [.light, .dark])
        draft.mode = .dark
        let set = draft.setColor(.accent, hex: "#3F7F3A")
        #expect(set)
        #expect(draft.spec.darkPalette?.accent.hex == "#3F7F3A")
        #expect(draft.spec.palette?.accent == moss.palette?.accent)
        #expect(draft.isChanged)
        let refused = draft.setColor(.accent, hex: "green")
        #expect(!refused)
        #expect(draft.hex(.accent) == "#3F7F3A")
    }

    @Test func warningsFollowTheEdits() {
        var draft = ThemeDraft(moss)
        #expect(draft.warnings.isEmpty)
        draft.mode = .light
        _ = draft.setColor(.text, hex: "#D0D0D0")
        #expect(draft.warnings.contains { $0.hasPrefix("light text on canvas") })
        draft.revert()
        #expect(draft.warnings.isEmpty && !draft.isChanged)
    }

    @Test func switchingToSystemFillsTheMissingPalette() throws {
        var draft = ThemeDraft(ThemeCatalog().spec("gallery"))
        #expect(draft.modes == [.light])
        draft.appearance = .system
        #expect(draft.modes == [.light, .dark])
        #expect(draft.spec.darkPalette == draft.spec.palette)
        draft.appearance = .dark
        #expect(draft.modes == [.dark])
        #expect(draft.mode == .dark)
    }

    @Test func detailsAreValidatedAndSaveWritesTheThemeFile() throws {
        var draft = ThemeDraft(moss)
        draft.name = "  "
        #expect(draft.problems == ["Give the theme a name."])
        draft.name = "Forest"
        draft.cornerRadius = 30
        #expect(draft.spec.cornerRadius == 24)
        draft.grain = 0.5
        #expect(draft.palette.grain == 0.2)
        #expect(draft.problems.isEmpty)
        let saved = try ThemeFile.decode(draft.fileData, source: .user(fileName: "moss.json"))
        #expect(saved.name == "Forest")
        #expect(saved.cornerRadius == 24)
    }
}
