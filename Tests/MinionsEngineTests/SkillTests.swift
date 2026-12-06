import Foundation
import MinionsCore
import MinionsEngine
import MinionsStore
import Testing

// p8-skills (RT-018, BL-004, D-047): instructions and static text resources only (EXT-005).

private let review = SkillDraft(
    name: "code-review",
    description: "Review a change for correctness, then style.",
    instructions: "Read the diff first. List bugs before nits.",
    resources: ["checklist.md": "- tests\n- errors\n"]
)

@Suite struct SkillDraftTests {
    @Test func aGoodDraftHasNoProblems() {
        #expect(review.problems.isEmpty)
    }

    @Test func namesAreLowerCaseSlugs() {
        for good in ["a", "code-review", "x1-y2"] { #expect(Skill.isValidName(good)) }
        for bad in ["", "Code", "a--b", "-a", "a-", "a b", "a_b", String(repeating: "a", count: 65), "é"] {
            #expect(!Skill.isValidName(bad), "\(bad)")
        }
    }

    @Test func resourcePathsArePlainAndRelative() {
        for good in ["a.md", "templates/report.md", "a/b/c/d/e.txt"] {
            #expect(Skill.isValidResourcePath(good))
        }
        for bad in [
            "", "/etc/passwd", "../x", "a/../b", ".hidden", "a//b", "SKILL.md", "a/b/c/d/e/f.txt", "a b",
        ] {
            #expect(!Skill.isValidResourcePath(bad), "\(bad)")
        }
    }

    @Test func limitsAreEnforced() {
        var big = review
        big.instructions = String(repeating: "x", count: Skill.maxInstructionsBytes + 1)
        #expect(!big.problems.isEmpty)
        var many = review
        many.resources = Dictionary(uniqueKeysWithValues: (0...Skill.maxResources).map { ("r\($0).md", "x") })
        #expect(!many.problems.isEmpty)
        var binary = review
        binary.resources = ["a.bin": "x\0y"]
        #expect(!binary.problems.isEmpty)
        #expect(!SkillDraft(name: "a", description: " ", instructions: "x").problems.isEmpty)
    }
}

@Suite struct SkillFolderTests {
    @Test func aFolderRoundTrips() throws {
        var draft = review
        draft.description = "Says \"why\": a\\b"
        let parsed = try SkillFolder.parse(files: SkillFolder.render(draft))
        #expect(parsed == draft)
    }

    @Test func frontMatterIsReadAndExtraKeysIgnored() throws {
        let manifest = """
            ---
            name: pdf-notes
            description: 'Take notes from a PDF''s text.'
            license: MIT
            allowed-tools:
              - Read
            ---
            # PDF notes

            Summarise each section.
            """
        let draft = try SkillFolder.parse(files: [
            "SKILL.md": Data(manifest.utf8),
            ".DS_Store": Data([0, 1, 2]),
            "examples/one.md": Data("example".utf8),
        ])
        #expect(draft.name == "pdf-notes")
        #expect(draft.description == "Take notes from a PDF's text.")
        #expect(draft.instructions == "# PDF notes\n\nSummarise each section.")
        #expect(draft.resources == ["examples/one.md": "example"])
    }

    @Test func badFoldersAreRefused() {
        #expect(throws: SkillError.self) { try SkillFolder.parse(files: [:]) }
        #expect(throws: SkillError.self) {
            try SkillFolder.parse(files: ["SKILL.md": Data("no front matter".utf8)])
        }
        #expect(throws: SkillError.self) {
            try SkillFolder.parse(files: [
                "SKILL.md": Data("---\nname: a\ndescription: b\n---\nc".utf8),
                "tool.bin": Data([0xFF, 0x00, 0xFE]),
            ])
        }
        #expect(throws: SkillError.self) {
            try SkillFolder.parse(files: [
                "SKILL.md": Data("---\nname: Bad Name\ndescription: b\n---\nc".utf8)
            ])
        }
    }

    @Test func writeThenReadFromDisk() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(
            "skills-\(UUID().uuidString)"
        )
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let folder = try SkillFolder.write(review, into: parent)
        #expect(folder.lastPathComponent == "code-review")
        #expect(try SkillFolder.read(folder) == review)
        #expect(throws: SkillError.self) { try SkillFolder.write(review, into: parent) }
    }
}

@Suite struct SkillStoreTests {
    @Test func savesVersionAndKeepHistory() async throws {
        let stores = try MinionsStores.inMemory()
        let first = try await stores.skills.save(review)
        #expect(first.version == 1)
        #expect(try await stores.skills.save(review).version == 1)  // unchanged: same version
        var edited = review
        edited.instructions += " Be brief."
        #expect(try await stores.skills.save(edited).version == 2)
        #expect(try await stores.skills.skill(name: "code-review")?.instructions == edited.instructions)
        #expect(try await stores.skills.versions(name: "code-review").map(\.version) == [2, 1])
        #expect(try await stores.skills.skills().map(\.name) == ["code-review"])
        await #expect(throws: SkillError.self) {
            try await stores.skills.save(SkillDraft(name: "x", description: "", instructions: "y"))
        }
    }

    @Test func aSkillInUseCannotBeDeleted() async throws {
        let stores = try MinionsStores.inMemory()
        try await stores.skills.save(review)
        var agent = AgentProfile(name: "Reviewer", instructions: "x", skills: ["code-review"])
        try await stores.agents.saveAgent(agent)
        await #expect(throws: SkillError.inUse(skill: "code-review", agents: ["Reviewer"])) {
            try await stores.skills.delete(name: "code-review")
        }
        agent.skills = []
        try await stores.agents.saveAgent(agent)
        try await stores.skills.delete(name: "code-review")
        #expect(try await stores.skills.skill(name: "code-review") == nil)
        // A name's history isn't reused.
        #expect(try await stores.skills.save(review).version == 2)
        await #expect(throws: SkillError.self) { try await stores.skills.delete(name: "nope") }
    }

    @Test func agentsHoldAFewValidlyNamedSkills() async throws {
        let stores = try MinionsStores.inMemory()
        for skills in [["Bad Name"], ["a", "a"], (0...Skill.maxPerAgent).map { "s\($0)" }] {
            await #expect(throws: TaskStoreError.self) {
                try await stores.agents.saveAgent(AgentProfile(name: "A", instructions: "x", skills: skills))
            }
        }
    }
}

@Suite struct SkillRuntimeTests {
    private func rig(skills: [String]) async throws -> (EngineStores, TaskRecord) {
        let stores = try MinionsStores.inMemory()
        let agent = AgentProfile(name: "Reviewer", instructions: "You review code.", skills: skills)
        try await stores.agents.saveAgent(agent)
        let task = try await stores.lifecycle.create(NewTask(agentID: agent.id, request: "review"), by: .user)
        return (stores, task)
    }

    private func loop(_ stores: EngineStores, _ model: LoopScriptModel) -> AgentLoop {
        var registry = ToolRegistry([AskUserTool()])
        registry.register(provider: SkillResourceProvider())
        return AgentLoop(stores: stores, model: model, tools: registry)
    }

    @Test func theAgentsSkillsAreInItsPromptAndTheirResourcesReadable() async throws {
        let (stores, task) = try await rig(skills: ["code-review"])
        try await stores.skills.save(review)
        let model = LoopScriptModel([
            callTurn(SkillResourceTool.name, args: #"{"skill": "code-review", "path": "checklist.md"}"#),
            answerTurn("done"),
        ])
        let done = try await loop(stores, model).run(taskID: task.id)
        #expect(done.state == .completed)
        let system = try #require(model.requests.first?.messages.first?.content)
        #expect(system.hasPrefix("You review code."))
        #expect(system.contains("### Skill: code-review\nWhen it applies: Review a change"))
        #expect(system.contains("List bugs before nits."))
        #expect(system.contains("checklist.md"))
        #expect(model.requests.first?.tools.map(\.name).contains(SkillResourceTool.name) == true)
        #expect(model.requests.last?.messages.last?.content == "- tests\n- errors\n")
        let steps = try await stores.tasks.detail(id: task.id)?.steps.map(\.content) ?? []
        #expect(steps.contains("Skills: code-review v1"))
    }

    @Test func noSkillsNoSectionAndNoTool() async throws {
        let (stores, task) = try await rig(skills: [])
        let model = LoopScriptModel([answerTurn("ok")])
        _ = try await loop(stores, model).run(taskID: task.id)
        #expect(model.requests.first?.messages.first?.content.contains("## Your skills") == false)
        #expect(model.requests.first?.tools.map(\.name).contains(SkillResourceTool.name) == false)
    }

    @Test func aMissingSkillFailsTheTaskInsteadOfRunningWithoutIt() async throws {
        let (stores, task) = try await rig(skills: ["gone"])
        let model = LoopScriptModel([answerTurn("never")])
        let done = try await loop(stores, model).run(taskID: task.id)
        #expect(done.state == .failed)
        #expect(done.failureReason == "the agent's skill gone no longer exists (Skills page)")
        #expect(model.requests.isEmpty)
    }

    @Test func theResourceToolReadsOnlyTheAgentsOwnSkillsInPages() async throws {
        let long = String(repeating: "a", count: SkillResourceTool.pageCharacters + 10)
        var draft = review
        draft.resources = ["long.md": long]
        let skill = Skill(draft, version: 1)
        let task = TaskRecord(
            id: UUID(),
            agentID: UUID(),
            request: "r",
            grants: [],
            createdAt: Date(),
            updatedAt: Date()
        )
        let context = ToolContext(
            task: task,
            agent: AgentProfile(name: "A", instructions: "x"),
            skills: [skill]
        )
        let tool = SkillResourceTool()
        guard
            case .result(let page) = try await tool.call(
                argumentsJSON: #"{"skill": "code-review", "path": "long.md"}"#,
                context: context
            )
        else {
            Issue.record("expected a page")
            return
        }
        #expect(page.hasSuffix("call again with offset \(SkillResourceTool.pageCharacters)]"))
        #expect(
            try await tool.call(
                argumentsJSON: #"{"skill": "code-review", "path": "long.md", "offset": 24000}"#,
                context: context
            )
                == .result(String(repeating: "a", count: 10))
        )
        guard
            case .failure = try await tool.call(
                argumentsJSON: #"{"skill": "other", "path": "long.md"}"#,
                context: context
            )
        else {
            Issue.record("expected a failure")
            return
        }
        guard
            case .failure = try await tool.call(
                argumentsJSON: #"{"skill": "code-review", "path": "../x"}"#,
                context: context
            )
        else {
            Issue.record("expected a failure")
            return
        }
    }
}
