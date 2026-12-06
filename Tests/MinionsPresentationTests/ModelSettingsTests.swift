import Foundation
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsPresentation

// RT-007 (D-036): Settings ▸ Models, the profile editor and an agent's model picker.

@Suite struct ProfileDraftTests {
    @Test func blankFieldsKeepTheDefaultsAndNumbersAreParsed() throws {
        var draft = ProfileDraft()
        draft.temperature = "0.3"
        draft.topK = " 40 "
        draft.maxTokens = "4096"
        draft.prompt = "Prefer short answers."
        let s = try draft.settings()
        #expect(s.temperature == 0.3 && s.topK == 40 && s.maxTokens == 4096)
        #expect(s.topP == nil && s.minP == nil && s.repetitionPenalty == nil)
        #expect(s.prompt == "Prefer short answers.")
    }

    @Test func badInputSaysWhichField() {
        var draft = ProfileDraft()
        draft.topP = "lots"
        #expect(throws: ModelProfileError.invalid("Top-p isn't a number.")) { try draft.settings() }
        draft.topP = ""
        draft.topK = "2.5"
        #expect(throws: ModelProfileError.invalid("Top-k must be a whole number.")) { try draft.settings() }
        draft.topK = ""
        draft.temperature = "3"
        #expect(throws: ModelProfileError.invalid("Temperature must be from 0 to 2.")) {
            try draft.settings()
        }
    }

    @Test func aDraftStartsFromTheCurrentVersion() {
        let profile = ModelProfile(
            model: "m",
            taskType: .code,
            version: 3,
            settings: GenerationSettings(temperature: 0.2, topP: 0.95, repetitionPenalty: 1.1, prompt: "x")
        )
        let draft = ProfileDraft(profile.settings)
        #expect(draft.temperature == "0.2" && draft.topP == "0.95" && draft.repetitionPenalty == "1.1")
        #expect(draft.topK == "" && draft.prompt == "x")
        #expect(ProfileDraft(nil) == ProfileDraft())
    }

    @Test func historyIsNewestFirstForOneModelAndType() {
        let p = { (v: Int, t: TaskType) in
            ModelProfile(model: "m", taskType: t, version: v, settings: .init())
        }
        let all = [
            p(1, .general), p(2, .general), p(1, .code),
            ModelProfile(model: "x", taskType: .general, version: 5, settings: .init()),
        ]
        #expect(ProfileDraft.history(of: "m", type: .general, in: all).map(\.version) == [2, 1])
    }

    @Test func summaryNamesOnlyWhatIsSet() {
        #expect(ProfileDraft.summary(nil) == "App defaults")
        #expect(
            ProfileDraft.summary(GenerationSettings(temperature: 0.2, topK: 40, maxTokens: 900, prompt: "x"))
                == "temperature 0.2 · top-k 40 · max 900 tokens · prompt addition"
        )
    }
}

@Suite struct ModelChoiceOptionsTests {
    @Test func defaultFirstThenInstalledModels() {
        let options = AgentModelOptions(installed: ["b", "a"], defaultModel: "a", current: nil)
        #expect(options.items.map(\.label) == ["Default (a)", "a", "b"])
        #expect(options.items.map(\.value) == [nil, "a", "b"])
        #expect(options.warning == nil)
    }

    @Test func aMissingModelStaysVisibleWithAWarning() {
        let options = AgentModelOptions(installed: ["a"], defaultModel: "a", current: "gone")
        #expect(options.items.last?.label == "gone (not installed)")
        #expect(
            options.warning
                == "gone isn't installed: this agent's tasks will fail until it is, or another is chosen."
        )
    }

    @Test func noModelsAtAll() {
        let options = AgentModelOptions(installed: [], defaultModel: nil, current: nil)
        #expect(options.items.map(\.label) == ["Default (none installed)"])
    }

    @Test func sizesReadNaturally() {
        let row = ModelRow(ModelEntry(id: "q", sizeBytes: 128_400_000_000, isLoaded: true), defaultID: "q")
        #expect(row.detail == "128.4 GB · loaded · default")
        let other = ModelRow(ModelEntry(id: "g", sizeBytes: 3_400_000_000), defaultID: "q")
        #expect(other.detail == "3.4 GB")
    }
}

@Suite struct DraftModelFieldsTests {
    @Test func anAgentDraftKeepsAndChangesItsModel() {
        let agent = AgentProfile(name: "Coder", instructions: "Code.", model: "big")
        var draft = AgentDraft(agent)
        #expect(draft.model == "big" && !draft.isChanged)
        draft.model = nil
        #expect(draft.isChanged)
        #expect(draft.profile().model == nil)
    }

    @Test func aTaskDraftCarriesItsType() throws {
        var draft = TaskDraft(agent: AgentProfile(name: "A", instructions: "x"), webEnabled: false)
        draft.request = "fix it"
        draft.taskType = .code
        #expect(try draft.newTask().taskType == .code)
    }
}

// D-097: the profile editor's Thinking choice (Default / On / Off).
@Suite struct ProfileThinkingTests {
    @Test func theDraftCarriesThinkingAndTheSummarySaysIt() throws {
        var draft = ProfileDraft()
        #expect(try draft.settings().thinking == nil)
        draft.thinking = false
        let settings = try draft.settings()
        #expect(settings.thinking == false)
        #expect(ProfileDraft(settings).thinking == false)
        #expect(ProfileDraft.summary(settings) == "thinking off")
        draft.thinking = true
        #expect(ProfileDraft.summary(try draft.settings()) == "thinking on")
    }
}

// D-101: an external engine's row says where it runs, not a size.
@Suite struct ExternalEngineRowTests {
    @Test func theRowNamesTheEngine() {
        let row = ModelRow(
            ModelEntry(id: "Inkling", sizeBytes: 900, external: "Claude style at 192.168.1.20:8000"),
            defaultID: "Inkling"
        )
        #expect(row.detail == "External: Claude style at 192.168.1.20:8000 · default")
    }
}
