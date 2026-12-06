import Testing

@testable import MinionsPresentation

/// D-125 (user 5 Dec: "so users don't accidentally make 2 project names for the same one").
@Suite struct ProjectNamesTests {
    let existing = ["Website relaunch", "Q4 security review", "Infra", "Book 2: The Harbour"]

    @Test func spellingsThatDifferOnlyInCaseSpacingOrPunctuationAreTheSameProject() {
        for typed in ["website relaunch", "  Website   Relaunch ", "website-relaunch", "Wébsite_Relaunch"] {
            #expect(ProjectNames.resolve(typed, among: existing) == .existing("Website relaunch"), "\(typed)")
        }
        #expect(
            ProjectNames.resolve("book 2 the harbour", among: existing) == .existing("Book 2: The Harbour")
        )
    }

    @Test func aNearMissIsOfferedNotSilentlyChanged() {
        #expect(
            ProjectNames.resolve("Webiste relaunch", among: existing)
                == .similar("Webiste relaunch", ["Website relaunch"])
        )
        #expect(
            ProjectNames.resolve("Q4 security reviews", among: existing)
                == .similar("Q4 security reviews", ["Q4 security review"])
        )
    }

    @Test func aDifferentNameIsNew() {
        #expect(ProjectNames.resolve("Book 3", among: existing) == .new("Book 3"))
        // Short names only match exactly: "Infra" and "Intra" are different projects.
        #expect(ProjectNames.resolve("Intra", among: existing) == .new("Intra"))
        #expect(ProjectNames.resolve("Infra 2", among: existing) == .new("Infra 2"))
    }

    @Test func blankIsNoProject() {
        #expect(ProjectNames.resolve("   ", among: existing) == ProjectNames.Resolution.none)
        #expect(ProjectNames.resolve(nil, among: existing) == ProjectNames.Resolution.none)
    }

    @Test func duplicatesAlreadyInTheDataAreGrouped() {
        let names = ["Website relaunch", "website-relaunch", "Webiste relaunch", "Infra", "Intra", "Docs"]
        let groups = ProjectNames.likelyDuplicates(names)
        #expect(groups == [["Webiste relaunch", "Website relaunch", "website-relaunch"]])
    }

    @Test func theMostUsedSpellingIsSuggestedAsTheOneToKeep() {
        let counts = ["website-relaunch": 2, "Website relaunch": 9, "Webiste relaunch": 1]
        #expect(ProjectNames.keeper(of: Array(counts.keys), counts: counts) == "Website relaunch")
    }
}
