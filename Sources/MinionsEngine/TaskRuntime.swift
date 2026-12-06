import Foundation
import MinionsCore

// The composition every front-end shares: the tools that run in the host process, the sandbox
// tools over the backend's runtime, the agent loop over the backend's model, and the queue that
// drains tasks through it. App and CLI call `makeTaskQueue()` once, after `recoverAtLaunch()`.

extension MinionsEngine {
    /// Tools that run in the host process and need no sandbox or network: the read-only workspace
    /// tools (each behind `workspaceRead`), `ask_user`, the artifact tools, messaging (behind
    /// `messaging`) and delegation (behind `delegation`).
    public func hostTools(coordinator: TaskCoordinator) -> [any ToolHandler] {
        WorkspaceTools.all + EditTools.all(stores: stores) + [AskUserTool()]
            + ArtifactTools.all(stores: stores)
            + MessagingTools.all(stores: stores)
            + DelegationTools.all(stores: stores, coordinator: coordinator)
            + ImproverTools.all(stores: stores, help: help)
    }

    /// The sandboxes of this process's tasks, on the backend's runtime (ST-001), each recorded as
    /// a workspace copy the user can review (ST-002).
    public func makeSandboxSessions() -> SandboxSessions {
        SandboxSessions(runtime: backend.sandbox, copies: stores.workspaceCopies, tasks: stores.tasks)
    }

    /// The web sessions of this process's tasks over the backend's web (ST-004), with the web
    /// switch off until the front-end turns it on.
    public func makeWebSessions() -> WebSessions {
        WebSessions(fetcher: backend.web, audit: stores.audit)
    }

    /// Every tool a task may be offered: the host tools plus `run_command` and `write_file` in the
    /// task's sandbox (behind `sandbox`) and `web_search` / `web_fetch` (behind their grants).
    public func allTools(coordinator: TaskCoordinator, sandboxes: SandboxSessions, web: WebSessions)
        -> [any ToolHandler]
    {
        // Sandbox tools first: a small model reaches for the first tool that looks like "files".
        SandboxTools.all(sessions: sandboxes) + ToolsetTools.all(sessions: sandboxes, stores: stores)
            + hostTools(coordinator: coordinator)
            + WebTools.all(sessions: web, audit: stores.audit)
    }

    /// Every tool, plus the tools of a task's published toolset (D-043).
    public func registry(coordinator: TaskCoordinator, sandboxes: SandboxSessions, web: WebSessions)
        -> ToolRegistry
    {
        var registry = ToolRegistry(allTools(coordinator: coordinator, sandboxes: sandboxes, web: web))
        registry.register(provider: ToolsetCallProvider(sessions: sandboxes))
        registry.register(provider: SkillResourceProvider())
        return registry
    }

    public func makeAgentLoop(
        options: AgentLoopOptions = AgentLoopOptions(),
        coordinator: TaskCoordinator = TaskCoordinator(),
        sandboxes: SandboxSessions? = nil,
        web: WebSessions? = nil,
        pause: PauseGate = PauseGate(),
        approvals: RiskyCallApprovals? = nil
    ) -> AgentLoop {
        let sandboxes = sandboxes ?? makeSandboxSessions()
        let web = web ?? makeWebSessions()
        return AgentLoop(
            stores: stores,
            model: backend.model,
            tools: registry(coordinator: coordinator, sandboxes: sandboxes, web: web),
            options: options,
            sandboxes: sandboxes,
            webSessions: web,
            models: backend.models,
            pause: pause,
            approvals: approvals
        )
    }

    /// The task queue for this process. Not started: call `start()` after launch recovery.
    /// The app-wide web switch starts off: turn it on with `TaskQueue.setWebAccess`.
    /// `approvals`: the owner's risky-call mode (D-070); nil means stop mode (no one to ask).
    public func makeTaskQueue(
        options: AgentLoopOptions = AgentLoopOptions(),
        maxConcurrent: Int = 3,
        approvals: RiskyCallApprovals? = nil
    ) -> TaskQueue {
        let coordinator = TaskCoordinator()
        return TaskQueue(
            loop: makeAgentLoop(options: options, coordinator: coordinator, approvals: approvals),
            maxConcurrent: maxConcurrent,
            coordinator: coordinator
        )
    }
}
