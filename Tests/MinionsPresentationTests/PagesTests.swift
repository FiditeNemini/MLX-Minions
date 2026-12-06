import Foundation
import MinionsCore
import MinionsEngine
import Testing

@testable import MinionsPresentation

// p6-pages: Artifacts (RT-016), Messages (RT-015) and Audit (ST-007).

private let scout = UUID()
private let atlas = UUID()
private let taskA = UUID()
private let names = PageNames(
    agents: [scout: "Scout", atlas: "Atlas"],
    tasks: [taskA: "Summarise the release notes\nand more"]
)

private func artifact(
    _ name: String,
    _ type: String = "text/markdown",
    bytes: Int64 = 1200,
    at: TimeInterval = 0
)
    -> ArtifactRecord
{
    ArtifactRecord(
        id: UUID(),
        sha256: String(repeating: "a", count: 64),
        byteSize: bytes,
        name: name,
        mediaType: type,
        taskID: taskA,
        agentID: scout,
        createdAt: Date(timeIntervalSince1970: at)
    )
}

@Suite struct PagesTests {
    // MARK: Names

    @Test func taskTitlesAreTheRequestsFirstLineShortened() {
        #expect(names.task(taskA) == "Summarise the release notes")
        #expect(names.task(UUID()) == "Deleted task")
        #expect(names.agent(UUID()) == "Unknown agent")
        let long = PageNames(agents: [:], tasks: [taskA: String(repeating: "x", count: 200)])
        #expect(long.task(taskA).count == 80)
        #expect(long.task(taskA).hasSuffix("…"))
    }

    // MARK: Artifacts

    @Test func artifactRowsNameKindSizeAgentAndTask() {
        let rows = ArtifactList.rows(
            [artifact("notes.md"), artifact("data.json", "application/json", bytes: 3)],
            names
        )
        #expect(rows.map(\.kind) == ["Markdown", "JSON"])
        #expect(rows[0].agent == "Scout")
        #expect(rows[0].task == "Summarise the release notes")
        #expect(rows[0].size == ByteCountFormatter.string(fromByteCount: 1200, countStyle: .file))
    }

    @Test func artifactSearchMatchesNameAgentAndTask() {
        let rows = ArtifactList.rows([artifact("notes.md"), artifact("plan.txt", "text/plain")], names)
        #expect(ArtifactList.filter(rows, query: "PLAN").map(\.name) == ["plan.txt"])
        #expect(ArtifactList.filter(rows, query: "scout").count == 2)
        #expect(ArtifactList.filter(rows, query: "release").count == 2)
        #expect(ArtifactList.filter(rows, query: "  ").count == 2)
        #expect(ArtifactList.filter(rows, query: "zzz").isEmpty)
    }

    @Test func previewsByContent() {
        #expect(
            ArtifactPreview.make(Data("# Hi".utf8), name: "a.md", mediaType: "text/markdown")
                == .markdown("# Hi")
        )
        #expect(
            ArtifactPreview.make(Data("x=1".utf8), name: "a.txt", mediaType: "text/plain") == .text("x=1")
        )
        #expect(
            ArtifactPreview.make(Data("{}".utf8), name: "a.json", mediaType: "application/json")
                == .text("{}")
        )
        // An extension says markdown even when the type is generic.
        #expect(
            ArtifactPreview.make(Data("# Hi".utf8), name: "a.md", mediaType: "application/octet-stream")
                == .markdown("# Hi")
        )
        #expect(
            ArtifactPreview.make(Data([0xFF, 0xFE, 0x00]), name: "b", mediaType: "text/plain") == .binary(3)
        )
        let big = Data(repeating: 0x61, count: ArtifactPreview.maxBytes + 1)
        #expect(ArtifactPreview.make(big, name: "a.txt", mediaType: "text/plain") == .tooLarge(big.count))
    }

    @Test func stagePathSuggestionIsAPlainRelativePath() {
        #expect(ArtifactList.suggestedPath(for: "notes.md") == "notes.md")
        #expect(ArtifactList.suggestedPath(for: "../../etc/passwd") == "passwd")
        #expect(ArtifactList.suggestedPath(for: ".hidden") == "artifact.txt")
        #expect(ArtifactList.suggestedPath(for: "") == "artifact.txt")
    }

    // MARK: Messages

    @Test func messageRowsShowSenderRecipientAndAttachmentNames() {
        let file = artifact("notes.md")
        let message = AgentMessage(
            id: UUID(),
            senderAgentID: scout,
            senderTaskID: taskA,
            recipientAgentID: atlas,
            text: "Here are the notes.",
            artifactIDs: [file.id, UUID()],
            createdAt: Date()
        )
        let rows = MessageList.rows([message], names, artifacts: [file.id: file.name])
        #expect(rows.first?.from == "Scout" && rows.first?.to == "Atlas")
        #expect(rows.first?.attachments == ["notes.md", "Deleted artifact"])
        #expect(rows.first?.task == "Summarise the release notes")
        #expect(MessageList.filter(rows, agent: atlas).count == 1)
        #expect(MessageList.filter(rows, agent: scout).count == 1)
        #expect(MessageList.filter(rows, agent: UUID()).isEmpty)
        #expect(MessageList.filter(rows, agent: nil).count == 1)
    }

    // MARK: Audit

    @Test func auditRowsReadAsSentences() throws {
        let entry = AuditEntry(
            sequence: 7,
            timestampMs: 1_000,
            actor: .agent(id: scout, name: "Scout"),
            action: .toolCall,
            outcome: .denied,
            taskID: taskA,
            parentSequence: nil,
            detail: try AuditDetail([
                "tool": .string("read_file"), "refusal": .string("not_granted"), "n": .int(2),
            ]),
            previousHash: .genesis,
            hash: .genesis
        )
        let row = try #require(AuditPage.rows([entry], names).first)
        #expect(row.id == 7)
        #expect(row.actor == "Scout")
        #expect(row.action == "Tool call")
        #expect(row.task == "Summarise the release notes")
        #expect(row.detail == "n: 2 · refusal: not_granted · tool: read_file")
        #expect(AuditPage.title(.artifactStaged) == "Artifact staged")
        #expect(AuditPage.title(.webRequest) == "Web request")
    }

    @Test func auditFilterDraftBuildsTheStoreFilter() {
        var draft = AuditFilterDraft()
        #expect(draft.filter == AuditFilter.all)
        #expect(!draft.isActive)
        draft.action = .toolCall
        draft.outcome = .denied
        draft.taskID = taskA
        #expect(draft.filter == AuditFilter(taskID: taskA, action: .toolCall, outcome: .denied))
        #expect(draft.isActive)
    }

    @Test func verificationSummary() {
        let head = AuditHash.genesis
        let intact = AuditPage.summary(AuditVerification(entryCount: 42, head: head, firstBreak: nil))
        #expect(intact.intact)
        #expect(
            intact.text == "Chain intact: 42 entries checked. Head \(String(head.description.prefix(12)))…"
        )
        let broken = AuditPage.summary(
            AuditVerification(
                entryCount: 42,
                head: head,
                firstBreak: AuditBreak(sequence: 9, reason: .hashMismatch)
            )
        )
        #expect(!broken.intact)
        #expect(broken.text == "Chain broken at entry 9: its content does not match its hash.")
    }

    @Test func olderPagesStartBelowTheOldestShownEntry() {
        #expect(AuditPage.before(shown: []) == nil)
        #expect(AuditPage.before(shown: [AuditRowStub(id: 50), AuditRowStub(id: 12)].map(\.id)) == 12)
    }
}

private struct AuditRowStub { let id: Int64 }
