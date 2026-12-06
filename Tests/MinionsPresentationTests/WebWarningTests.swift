import Foundation
import MinionsCore
import Testing

@testable import MinionsPresentation

// D-070: warn at New Task when a request names a website the task can't open.
@Suite struct WebWarningTests {
    @Test func findsWebsitesButNotFileNames() {
        #expect(TaskDraft.website(in: "find the latest 10 articles on stuff.co.nz please") == "stuff.co.nz")
        #expect(TaskDraft.website(in: "read https://Example.org/news?id=1") == "example.org")
        #expect(TaskDraft.website(in: "see www.rnz.co.nz") == "www.rnz.co.nz")
        #expect(TaskDraft.website(in: "fix main.py and update README.md") == nil)
        #expect(TaskDraft.website(in: "sum the numbers in data.csv") == nil)
    }

    @Test func saysWhyTheSiteCannotBeOpened() {
        let web: Set<Capability> = [.webSearch, .webFetch]
        let agent = AgentProfile(name: "Scout", instructions: "", allowedCapabilities: web.union([.sandbox]))
        var draft = TaskDraft(agent: agent, webEnabled: true)
        draft.request = "Summarise stuff.co.nz"
        #expect(draft.webWarning?.contains("no Web grant") == true)
        draft.toggle(.web)
        #expect(draft.webWarning == nil)

        var off = TaskDraft(agent: agent, webEnabled: false)
        off.request = "Summarise stuff.co.nz"
        #expect(off.webWarning?.contains("switched off") == true)

        var barred = TaskDraft(agent: AgentProfile(name: "Coder", instructions: ""), webEnabled: true)
        barred.request = "Summarise stuff.co.nz"
        #expect(barred.webWarning?.contains("isn't allowed") == true)

        var plain = TaskDraft(agent: agent, webEnabled: true)
        plain.request = "Write a haiku"
        #expect(plain.webWarning == nil)
    }
}
