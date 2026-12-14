import XCTest

/// p6-xcuitests: the app from its first screen, on a throwaway data folder and an empty models
/// folder (no 5 GB model, nothing touches the user's own data). Every page Phase 6 built is opened
/// and its key controls are checked; a few behaviours that need no model are exercised.
///
/// Run: `Scripts/ui-tests.sh` (takes over the mouse and keyboard for about two minutes).
final class MinionsAppUITests: XCTestCase {
    private var app: XCUIApplication!
    private var scratch: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("minions-uitest-\(UUID())")
        let models = scratch.appendingPathComponent("Models")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        app = XCUIApplication()
        app.launchEnvironment["MINIONS_DATA"] = scratch.appendingPathComponent("Data").path
        app.launchEnvironment["MINIONS_MODELS"] = models.path
    }

    override func tearDownWithError() throws {
        app.terminate()
        try? FileManager.default.removeItem(at: scratch)
    }

    private func launch(setupDone: Bool) {
        app.launchArguments = ["-setup.done", setupDone ? "YES" : "NO"]
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20))
    }

    private func open(_ page: String) {
        let row = app.outlines.staticTexts[page].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "sidebar has \(page)")
        row.click()
    }

    @discardableResult
    private func element(_ id: String, timeout: TimeInterval = 5) -> XCUIElement {
        let match = app.descendants(matching: .any)[id].firstMatch
        XCTAssertTrue(match.waitForExistence(timeout: timeout), "\(id) is shown")
        return match
    }

    /// Editors in a narrow pane use one column, so later fields sit below the fold: macOS UI tests
    /// don't scroll an element into view before clicking it, and the form makes off-screen rows
    /// lazily. Scrolls the form that holds `anchor` until `target` can be clicked.
    @discardableResult
    private func reveal(_ target: XCUIElement, inFormWith anchor: String) -> XCUIElement {
        let form = app.scrollViews.containing(.any, identifier: anchor).firstMatch
        for _ in 0..<15 where !(target.exists && target.isHittable) {
            form.scroll(byDeltaX: 0, deltaY: -200)
        }
        XCTAssertTrue(target.exists && target.isHittable, "\(target) can be clicked")
        return target
    }

    // MARK: First screen

    func testFirstLaunchOpensSetupWithTheModelMissing() {
        launch(setupDone: false)
        XCTAssertTrue(app.staticTexts["Welcome to MLX-Minions"].waitForExistence(timeout: 10))
        // The model check fails on an empty models folder and offers the download.
        XCTAssertTrue(app.descendants(matching: .any)["setup.model.action"].waitForExistence(timeout: 10))
    }

    func testEveryBuiltPageOpensFromTheSidebar() {
        launch(setupDone: true)
        // No model installed: the banner says so on every page but Setup.
        element("root.banner.noModel.setUp", timeout: 10)

        open("Dashboard")
        element("dashboard.page")
        open("Agents")
        element("agents.new")
        element("agents.addTeam")
        open("Tasks")
        element("tasks.list")
        open("Artifacts")
        element("artifacts.search")
        open("Messages")
        element("messages.agentFilter")
        open("Audit")
        element("audit.verify")
        open("Toolsets")
        // The page opens on Tools; the proposed toolsets' list is behind the Proposed tab.
        element("toolsets.tabs")
        app.radioButtons["Proposed"].firstMatch.click()
        element("toolsets.list")
        open("Help & Feedback")
        XCTAssertTrue(app.radioButtons["Ask"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.radioButtons["Feedback"].exists)
    }

    // MARK: Behaviour without a model

    func testANewAgentIsSavedAndListed() {
        launch(setupDone: true)
        open("Agents")
        element("agents.new").click()
        // A new agent starts with the cursor in Name (a synthetic click doesn't focus a grouped
        // Form's field, so the test relies on that).
        let name = element("agents.editor.name")
        name.typeText("Tester")
        // Save also needs instructions.
        let instructions = reveal(
            app.descendants(matching: .any)["agents.editor.instructions"].firstMatch,
            inFormWith: "agents.editor.name"
        )
        instructions.click()
        instructions.typeText("Answer briefly.")
        element("agents.editor.save").click()
        XCTAssertTrue(
            app.descendants(matching: .any)["agents.list"].staticTexts["Tester"].waitForExistence(timeout: 5)
        )
    }

    // p8-skills (RT-018): a skill is saved, then edited into version 2, then given to an agent.
    func testASkillIsSavedVersionedAndOfferedToAgents() {
        launch(setupDone: true)
        open("Skills")
        element("skills.new").click()
        element("skills.editor.name").typeText("tldr-first")
        let description = element("skills.editor.description")
        description.click()
        description.typeText("Puts a one-line summary first.")
        let instructions = element("skills.editor.instructions")
        instructions.click()
        instructions.typeText("Start every answer with TL;DR.")
        element("skills.editor.save").click()
        XCTAssertTrue(
            app.descendants(matching: .any)["skills.list"].staticTexts["tldr-first"].waitForExistence(
                timeout: 5
            )
        )
        let edited = element("skills.editor.instructions")
        edited.click()
        edited.typeText(" Keep it short.")
        element("skills.editor.save").click()
        XCTAssertTrue(app.staticTexts["Version 2"].waitForExistence(timeout: 5), "history lists version 2")

        open("Agents")
        element("agents.new").click()
        element("agents.editor.name")
        // The editor offers the skill (a switch in the grouped form, so found by identifier).
        reveal(
            app.descendants(matching: .any)["agents.editor.skill.tldr-first"].firstMatch,
            inFormWith: "agents.editor.name"
        )
    }

    func testNewTaskOffersToCreateAStarterAgent() {
        launch(setupDone: true)
        app.typeKey("n", modifierFlags: .command)
        element("composer.createScout").click()
        element("composer.agent")
        // Start stays off until there is a request.
        XCTAssertFalse(element("composer.start").isEnabled)
    }

    func testTheAuditChainVerifiesFromThePage() {
        launch(setupDone: true)
        open("Audit")
        element("audit.verify").click()
        let result = element("audit.verification", timeout: 10)
        XCTAssertTrue((result.label + (result.value as? String ?? "")).contains("Chain intact"))
    }

    func testEmptyPagesSaySoAndHelpAnswersFromTheGuideWithoutAModel() {
        launch(setupDone: true)
        open("Artifacts")
        XCTAssertTrue(app.staticTexts["No Artifacts"].waitForExistence(timeout: 5))
        open("Messages")
        XCTAssertTrue(app.staticTexts["No Messages"].waitForExistence(timeout: 5))
        open("Help & Feedback")
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.click()
        field.typeText("How do I apply the files a task changed?\r")
        // No model: the matching guide sections are the answer.
        XCTAssertTrue(
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'Review'"))
                .firstMatch.waitForExistence(timeout: 10)
        )
    }
}
