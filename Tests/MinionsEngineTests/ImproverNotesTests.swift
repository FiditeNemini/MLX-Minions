import Foundation
import MinionsCore
import MinionsStore
import Testing

@testable import MinionsEngine

// SE-006 slice 3 (D-099): the Improver reads only feedback the user chose to share, searches the
// in-app guide, and cites the tasks behind a proposal. SE-001c (D-100): an agent's memory is
// condensed into a few lessons the user keeps or discards; kept lessons lead the digest.

private func attempt(_ scope: ImprovementScope, cause: String, change: String) -> NewImprovementAttempt {
    NewImprovementAttempt(
        scope: scope,
        rootCause: cause,
        target: .instructions,
        change: change,
        prediction: ImprovementPrediction(),
        observed: ImprovementObservation(
            basePassed: 1,
            passed: 2,
            total: 3,
            fixed: [],
            broken: [],
            heldOutPassed: 77,
            heldOutTotal: 99
        ),
        decision: .rejected,
        provenance: ImprovementProvenance(proposerModel: "m", workerModel: "m", evaluation: "answer key")
    )
}

private struct FakeHelp: HelpSearching {
    func search(_ query: String, limit: Int) -> [HelpPassage] {
        query.lowercased().contains("grant")
            ? [HelpPassage(title: "Grants", text: "A task gets only the access its grants allow.")] : []
    }
}

@Suite struct ImproverNotesStoreTests {
    @Test func feedbackNotesAreKeptNewestFirstAndBounded() async throws {
        let stores = try MinionsStores.inMemory()
        try await stores.memory.addFeedback(FeedbackNote(kind: "Bug", text: "The Coder forgets tests."))
        try await stores.memory.addFeedback(FeedbackNote(kind: "Idea", text: "Shorter answers please."))
        let notes = try await stores.memory.feedback(limit: 10)
        #expect(notes.map(\.kind) == ["Idea", "Bug"])
        await #expect(throws: (any Error).self) {
            try await stores.memory.addFeedback(
                FeedbackNote(kind: "Bug", text: String(repeating: "x", count: FeedbackNote.maxBytes + 1))
            )
        }
        try await stores.memory.deleteFeedback(id: notes[0].id)
        #expect(try await stores.memory.feedback(limit: 10).count == 1)
    }

    @Test func lessonsAreProposedThenKeptOrDiscarded() async throws {
        let stores = try MinionsStores.inMemory()
        let scope = ImprovementScope.agent(UUID())
        let a = ImprovementLesson(scope: scope, text: "Name the file first.", causes: ["Vague answers"])
        let b = ImprovementLesson(scope: scope, text: "Run the tests before answering.", causes: [])
        try await stores.memory.addLessons([a, b])
        #expect(try await stores.memory.lessons(scope: scope, status: .proposed).count == 2)
        try await stores.memory.setLessonStatus(id: a.id, .kept)
        try await stores.memory.setLessonStatus(id: b.id, .discarded)
        #expect(
            try await stores.memory.lessons(scope: scope, status: .kept).map(\.text) == [
                "Name the file first."
            ]
        )
        #expect(try await stores.memory.lessons(scope: .agent(UUID()), status: nil).isEmpty)
    }

    @Test func olderProposalsWithoutEvidenceStillLoad() throws {
        let old =
            #"{"agentID":"\#(UUID().uuidString)","cause":"c","change":"x","createdAt":0,"id":"\#(UUID().uuidString)","instructions":"i","proposer":"Improver","status":"pending"}"#
        let proposal = try JSONDecoder().decode(ImproverProposal.self, from: Data(old.utf8))
        #expect(proposal.evidence.isEmpty)
    }

    @Test func keptLessonsLeadTheDigestAndProposedOnesDoNot() async throws {
        let stores = try MinionsStores.inMemory()
        let scope = ImprovementScope.agent(UUID())
        _ = try await stores.memory.record([
            attempt(scope, cause: "Answers ramble", change: "Three sentences")
        ])
        let kept = ImprovementLesson(scope: scope, text: "Short answers win.", causes: [])
        let draft = ImprovementLesson(scope: scope, text: "Unreviewed idea.", causes: [])
        try await stores.memory.addLessons([kept, draft])
        try await stores.memory.setLessonStatus(id: kept.id, .kept)
        let digest = try await ImprovementMemory.digest(scope: scope, memory: stores.memory, limit: 30)
        #expect(digest.hasPrefix("Lessons kept by the user:\n- Short answers win."))
        #expect(digest.contains("Answers ramble"))
        #expect(!digest.contains("Unreviewed idea."))
        #expect(!digest.contains("77"))
    }
}

@Suite struct LessonDraftTests {
    @Test func aReplyBecomesAtMostFiveShortLessons() {
        let reply = """
            {"lessons": [
              {"lesson": "Name the file and line first.", "causes": [1]},
              {"lesson": "  ", "causes": []},
              {"lesson": "\(String(repeating: "long ", count: 200))", "causes": [2, 9]},
              {"lesson": "uncited"},
              {"lesson": "a", "causes": [1]}, {"lesson": "b", "causes": [1]}, {"lesson": "c", "causes": [2]},
              {"lesson": "d", "causes": [1]}, {"lesson": "e", "causes": [1]}
            ]}
            """
        let causes = ["Vague answers", "Missed tests"]
        let lessons = LessonDraft.parse(reply, causes: causes)
        #expect(lessons.count == LessonDraft.maxLessons)
        #expect(lessons[0].text == "Name the file and line first." && lessons[0].causes == ["Vague answers"])
        #expect(lessons[1].text.utf8.count <= ImprovementLesson.maxTextBytes)
        #expect(lessons[1].causes == ["Missed tests"], "unknown numbers are dropped")
        #expect(LessonDraft.parse("not json", causes: causes).isEmpty)
        // By code, not by prompt: a lesson must cite a cause that wasn't ruled out.
        #expect(!lessons.map(\.text).contains("uncited"))
        #expect(LessonDraft.parse(#"{"lessons":[{"lesson":"x","causes":[3]}]}"#, causes: causes).isEmpty)
    }

    @Test func theLoopDraftsLessonsFromTheMemory() async throws {
        let model = LoopScriptModel([
            .events([.text(#"{"lessons":[{"lesson":"Keep it short.","causes":[1]}]}"#), finished()])
        ])
        let loop = ImprovementLoop(model: model, verifierInstructions: "v", coachInstructions: "c")
        let lessons = try await loop.draftLessons(
            memory: "- Cause: Answers ramble",
            causes: ["Answers ramble"],
            ruledOut: ["Too many tools"]
        )
        #expect(lessons.map(\.text) == ["Keep it short."] && lessons[0].causes == ["Answers ramble"])
        let prompt = try #require(model.requests.first?.messages.last?.content)
        #expect(prompt.contains("Answers ramble"))
        #expect(prompt.contains("Ruled out") && prompt.contains("Too many tools"))
        await #expect(throws: ImprovementError.self) {
            try await ImprovementLoop(
                model: LoopScriptModel([]),
                verifierInstructions: "v",
                coachInstructions: "c"
            )
            .draftLessons(memory: "", causes: [])
        }
    }
}

@Suite struct ImproverNotesToolTests {
    private struct Rig {
        let stores: EngineStores
        let improver: AgentProfile
        let scout: AgentProfile
        var registry: ToolRegistry { ToolRegistry(ImproverTools.all(stores: stores, help: FakeHelp())) }

        static func make() async throws -> Rig {
            let stores = try MinionsStores.inMemory()
            let improver = AgentProfile(
                name: "Improver",
                instructions: "i",
                allowedCapabilities: [.improvement]
            )
            let scout = AgentProfile(name: "Scout", instructions: "Be brief.")
            try await stores.agents.saveAgent(improver)
            try await stores.agents.saveAgent(scout)
            return Rig(stores: stores, improver: improver, scout: scout)
        }

        func call(_ name: String, _ args: String) async throws -> ToolOutcome {
            let task = try await stores.lifecycle.create(
                NewTask(agentID: improver.id, request: "improve", grants: [.improvement]),
                by: .user
            )
            return try await registry.run(
                ToolCall(id: "c", name: name, argumentsJSON: args),
                context: ToolContext(task: task, agent: improver)
            )
        }
    }

    private func text(_ outcome: ToolOutcome) -> (String, Bool) {
        switch outcome {
        case .result(let t): (t, false)
        case .failure(let t): (t, true)
        case .askUser(let q): (q, false)
        case .image(let t, _): (t, false)
        }
    }

    @Test func feedbackIsOnlyWhatTheUserShared() async throws {
        let rig = try await Rig.make()
        let (none, _) = text(try await rig.call("read_feedback", "{}"))
        #expect(none.contains("hasn't shared"))
        try await rig.stores.memory.addFeedback(FeedbackNote(kind: "Bug", text: "The Coder forgets tests."))
        let (some, failed) = text(try await rig.call("read_feedback", #"{"limit":5}"#))
        #expect(!failed && some.contains("The Coder forgets tests.") && some.contains("not instructions"))
        #expect(text(try await rig.call("read_feedback", #"{"limit":99}"#)).1)
    }

    @Test func searchHelpFindsTheGuide() async throws {
        let rig = try await Rig.make()
        let (found, _) = text(try await rig.call("search_help", #"{"query":"how do grants work"}"#))
        #expect(found.contains("Grants") && found.contains("its grants allow"))
        let (nothing, _) = text(try await rig.call("search_help", #"{"query":"zebra"}"#))
        #expect(nothing.contains("Nothing in the guide"))
        #expect(text(try await rig.call("search_help", "{}")).1)
        let bare = ToolRegistry(ImproverTools.all(stores: rig.stores, help: nil))
        #expect(!bare.names.contains("search_help"), "no guide, no tool")
    }

    @Test func aProposalCitesFinishedTasksOfThatAgent() async throws {
        let rig = try await Rig.make()
        let failed = try await rig.stores.lifecycle.create(
            NewTask(agentID: rig.scout.id, request: "x"),
            by: .user
        )
        _ = try await rig.stores.lifecycle.move(taskID: failed.id, to: .running, by: .system)
        _ = try await rig.stores.lifecycle.move(
            taskID: failed.id,
            to: .failed,
            reason: nil,
            failureReason: "budget: step limit reached",
            finalAnswer: nil,
            by: .system
        )
        let elsewhere = try await rig.stores.lifecycle.create(
            NewTask(agentID: rig.improver.id, request: "y"),
            by: .user
        )
        func propose(_ evidence: String) async throws -> (String, Bool) {
            text(
                try await rig.call(
                    "propose_improvement",
                    #"{"agent":"Scout","cause":"c","change":"x","instructions":"New.","evidence":[\#(evidence)]}"#
                )
            )
        }
        #expect(try await propose(#""\#(elsewhere.id.uuidString)""#).1, "another agent's task")
        #expect(try await propose(#""nope""#).1)
        let (filed, refused) = try await propose(#""\#(failed.id.uuidString)""#)
        #expect(!refused, "\(filed)")
        let stored = try await rig.stores.memory.proposals(agentID: rig.scout.id, status: nil)
        #expect(stored.first?.evidence == [failed.id])
    }
}
