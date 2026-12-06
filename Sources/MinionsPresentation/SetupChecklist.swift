import Foundation
import MinionsEngine

// p6-firstrun (OP-001): the first-run checklist (behavioural spec: Minions' `setup.rs` and
// `Setup.tsx`). Every check is worked out from facts the app reads afresh each time, so setup can
// stop and resume anywhere; a check that needs attention offers the one action that fixes it.
// Only the model is required: the container steps matter for Sandbox tasks alone.

/// How far Apple Container is set up on this Mac, first missing piece first.
public enum ContainerSetup: Sendable, Equatable {
    case notInstalled
    case serviceStopped(version: String)
    case imageMissing(version: String)
    case ready(version: String)
}

/// One progress report of the model download.
public struct DownloadProgress: Sendable, Equatable {
    public var path: String
    public var doneBytes: Int64
    public var totalBytes: Int64

    public init(path: String, doneBytes: Int64, totalBytes: Int64) {
        self.path = path
        self.doneBytes = doneBytes
        self.totalBytes = totalBytes
    }

    public var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }
}

/// The model download as this launch knows it. `running(nil, …)` is before the first byte, while
/// the store checks the files already there.
public enum ModelDownload: Sendable, Equatable {
    case idle
    case running(DownloadProgress?, rate: Double?)
    case failed(String)

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// Everything the checklist is worked out from.
public struct SetupFacts: Sendable, Equatable {
    public struct ModelInfo: Sendable, Equatable {
        public var id: String
        public var revision: String
        public var totalBytes: Int64

        public init(id: String, revision: String, totalBytes: Int64) {
            self.id = id
            self.revision = revision
            self.totalBytes = totalBytes
        }
    }

    /// The model MLX-Minions installs (`DefaultModel`).
    public var model: ModelInfo
    /// The store's status for it; nil when the models folder couldn't be read.
    public var modelStatus: ModelStatus?
    /// The model tasks use when their agent names none (D-036), if one is installed; nil: no
    /// model is installed and tasks can't run.
    public var defaultModel: String?
    public var download: ModelDownload
    /// nil while it is being checked.
    public var container: ContainerSetup?
    /// The container step being worked on now.
    public var working: SetupCheck.ID?
    /// Why a step's last action failed, shown until it is tried again.
    public var problems: [SetupCheck.ID: String]

    public init(
        model: ModelInfo,
        modelStatus: ModelStatus?,
        defaultModel: String?,
        download: ModelDownload,
        container: ContainerSetup?,
        working: SetupCheck.ID? = nil,
        problems: [SetupCheck.ID: String] = [:]
    ) {
        self.model = model
        self.modelStatus = modelStatus
        self.defaultModel = defaultModel
        self.download = download
        self.container = container
        self.working = working
        self.problems = problems
    }
}

public enum SetupAction: String, Sendable, Equatable {
    case downloadModel, pauseDownload, openInstaller, startService, downloadImage
}

public struct SetupCheck: Sendable, Equatable, Identifiable {
    public enum ID: String, Sendable, Hashable, CaseIterable {
        case model, containerTool, containerService, sandboxImage
    }

    public var id: ID
    public var title: String
    public var detail: String
    public var ok: Bool
    public var required: Bool
    /// Something is under way for this step (a download, a check, an action).
    public var working: Bool
    public var action: SetupAction?
    public var actionLabel: String?
    /// 0…1 when the step reports progress.
    public var progress: Double?

    init(
        _ id: ID,
        _ title: String,
        ok: Bool,
        required: Bool = false,
        working: Bool = false,
        detail: String,
        action: SetupAction? = nil,
        label: String? = nil,
        progress: Double? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.ok = ok
        self.required = required
        self.working = working
        self.action = action
        self.actionLabel = action == nil ? nil : label
        self.progress = progress
    }
}

public struct SetupChecklist: Sendable, Equatable {
    public var checks: [SetupCheck]

    public init(_ facts: SetupFacts) {
        checks = [Self.modelCheck(facts)] + Self.containerChecks(facts)
    }

    /// Every required check is done.
    public var canFinish: Bool { checks.allSatisfy { $0.ok || !$0.required } }

    public var finishLabel: String {
        if canFinish { return "Start Using MLX-Minions" }
        let model = checks.first { $0.id == .model }
        if model?.working == true { return "Downloading the model…" }
        return "Download the model to continue"
    }

    // MARK: The model

    static func modelCheck(_ f: SetupFacts) -> SetupCheck {
        let title = "The model"
        let total = ByteText.format(f.model.totalBytes)
        let loaded = f.defaultModel
        let ok = loaded != nil
        let using = loaded.map { "Tasks use \($0). " } ?? ""

        switch f.download {
        case .running(let progress, let rate):
            guard let progress else {
                return SetupCheck(
                    .model,
                    title,
                    ok: ok,
                    required: true,
                    working: true,
                    detail: "Checking the files already in the models folder…",
                    action: .pauseDownload,
                    label: "Pause"
                )
            }
            var parts = [
                "Downloading \(progress.path): \(ByteText.format(progress.doneBytes)) of \(ByteText.format(progress.totalBytes)) (\(Int(progress.fraction * 100))%)"
            ]
            if let rate, rate > 0 {
                parts.append("\(ByteText.format(Int64(rate)))/s")
                let left = Double(progress.totalBytes - progress.doneBytes) / rate
                parts.append(ByteText.remaining(seconds: left))
            }
            return SetupCheck(
                .model,
                title,
                ok: ok,
                required: true,
                working: true,
                detail: parts.joined(separator: ", ") + ".",
                action: .pauseDownload,
                label: "Pause",
                progress: progress.fraction
            )
        case .failed(let why):
            return SetupCheck(
                .model,
                title,
                ok: ok,
                required: true,
                detail: "\(why) Nothing downloaded is lost: the download picks up where it stopped.",
                action: .downloadModel,
                label: "Try Again"
            )
        case .idle:
            break
        }

        guard let status = f.modelStatus else {
            return SetupCheck(
                .model,
                title,
                ok: ok,
                required: true,
                detail: using
                    + "The models folder couldn't be read. Check that it exists and that you can open it."
            )
        }
        switch status {
        case .installed:
            if let loaded, loaded != f.model.id {
                return SetupCheck(
                    .model,
                    title,
                    ok: true,
                    required: true,
                    detail: "\(f.model.id) is installed and checked. Tasks use \(loaded), the default model."
                )
            }
            return SetupCheck(
                .model,
                title,
                ok: true,
                required: true,
                detail:
                    "\(f.model.id) is installed and checked. It loads when a task first needs it; choose other models in Settings ▸ Models."
            )
        case .absent:
            if let loaded {
                return SetupCheck(
                    .model,
                    title,
                    ok: true,
                    required: true,
                    detail: "Tasks use \(loaded). \(f.model.id) (\(total)) can be downloaded too.",
                    action: .downloadModel,
                    label: "Download Model"
                )
            }
            return SetupCheck(
                .model,
                title,
                ok: false,
                required: true,
                detail:
                    "Not downloaded yet: \(f.model.id), \(total) from Hugging Face, pinned to one revision and checked file by file. Until a model is installed, tasks can't run.",
                action: .downloadModel,
                label: "Download Model"
            )
        case .partial(let bytes, let of):
            return SetupCheck(
                .model,
                title,
                ok: ok,
                required: true,
                detail:
                    using
                    + "\(ByteText.format(bytes)) of \(ByteText.format(of)) downloaded. The download picks up where it stopped.",
                action: .downloadModel,
                label: "Resume Download"
            )
        case .damaged:
            return SetupCheck(
                .model,
                title,
                ok: ok,
                required: true,
                detail:
                    using
                    + "A file of \(f.model.id) is missing or the wrong size. Repairing downloads it again (\(total)); the damaged copy goes to the Trash.",
                action: .downloadModel,
                label: "Repair"
            )
        case .otherRevision(let revision):
            return SetupCheck(
                .model,
                title,
                ok: ok,
                required: true,
                detail:
                    using
                    + "Revision \(revision.prefix(7)) of \(f.model.id) is installed; this version of MLX-Minions uses \(f.model.revision.prefix(7)). Updating downloads it (\(total)); the old copy goes to the Trash.",
                action: .downloadModel,
                label: "Update Model"
            )
        case .unrecorded where loaded == f.model.id:
            return SetupCheck(
                .model,
                title,
                ok: true,
                required: true,
                detail:
                    "\(f.model.id) is in use from a folder MLX-Minions didn't download. Check and Use compares every file with the pinned list and records the folder if all match; if not, it downloads the model again and the folder goes to the Trash.",
                action: .downloadModel,
                label: "Check and Use"
            )
        case .unrecorded:
            return SetupCheck(
                .model,
                title,
                ok: ok,
                required: true,
                detail:
                    using
                    + "A \(f.model.id) folder is already in the models folder. MLX-Minions checks every file against its pinned list and uses the folder if all match; if not, it downloads the model again and the folder goes to the Trash.",
                action: .downloadModel,
                label: "Check and Use"
            )
        }
    }

    // MARK: Apple Container (optional: Sandbox tasks only)

    static func containerChecks(_ f: SetupFacts) -> [SetupCheck] {
        let why = "Needed only for tasks with the Sandbox grant."
        func step(
            _ id: SetupCheck.ID,
            _ title: String,
            done: Bool,
            detail: String,
            action: SetupAction?,
            label: String
        ) -> SetupCheck {
            if f.container == nil {
                return SetupCheck(id, title, ok: false, working: true, detail: "Checking…")
            }
            if f.working == id {
                return SetupCheck(id, title, ok: false, working: true, detail: "Working on it…")
            }
            let problem = (!done ? f.problems[id] : nil).map { $0 + " " } ?? ""
            return SetupCheck(
                id,
                title,
                ok: done,
                detail: problem + detail,
                action: done ? nil : action,
                label: label
            )
        }

        let version: String?
        let rank: Int
        switch f.container {
        case .notInstalled, nil: (version, rank) = (nil, 0)
        case .serviceStopped(let v): (version, rank) = (v, 1)
        case .imageMissing(let v): (version, rank) = (v, 2)
        case .ready(let v): (version, rank) = (v, 3)
        }

        return [
            step(
                .containerTool,
                "Apple's container tool",
                done: rank >= 1,
                detail: rank >= 1
                    ? "Installed (container \(version ?? "?"))."
                    : "Not installed. \(why) Get Apple's signed installer, open it and follow the prompts (it asks for an administrator password), then check again.",
                action: .openInstaller,
                label: "Get the Installer"
            ),
            step(
                .containerService,
                "Container service",
                done: rank >= 2,
                detail: rank >= 2
                    ? "Running."
                    : rank == 1
                        ? "Not running. \(why) Starting it the first time also downloads Apple's Linux kernel."
                        : "Comes with the container tool.",
                action: rank == 1 ? .startService : nil,
                label: "Start the Service"
            ),
            step(
                .sandboxImage,
                "Sandbox image",
                done: rank >= 3,
                detail: rank >= 3
                    ? "On this Mac, checked by its pinned digest."
                    : rank == 2
                        ? "Not on this Mac yet. \(why) It is downloaded once by its pinned digest; otherwise the first Sandbox task does it."
                        : "Downloaded once the service runs.",
                action: rank == 2 ? .downloadImage : nil,
                label: "Download Image"
            ),
        ]
    }
}

// MARK: Download speed

/// Download speed over a recent window, and a throttle so the screen updates a few times a second
/// rather than for every chunk.
public struct DownloadMeter: Sendable {
    public let window: TimeInterval
    public let interval: TimeInterval
    private var samples: [(at: Date, bytes: Int64)] = []
    private var lastReport: Date?

    public init(window: TimeInterval = 5, interval: TimeInterval = 0.25) {
        self.window = window
        self.interval = interval
    }

    public mutating func record(bytes: Int64, at now: Date) {
        if let last = samples.last, bytes < last.bytes { return }
        samples.append((now, bytes))
        let window = self.window
        samples.removeAll { now.timeIntervalSince($0.at) > window }
    }

    /// Bytes per second over the window; nil until two samples span some time.
    public var rate: Double? {
        guard let first = samples.first, let last = samples.last else { return nil }
        let seconds = last.at.timeIntervalSince(first.at)
        guard seconds > 0 else { return nil }
        return Double(last.bytes - first.bytes) / seconds
    }

    /// True at most once per `interval`, and always for the last byte.
    public mutating func shouldReport(done: Int64, total: Int64, at now: Date) -> Bool {
        if done >= total || lastReport.map({ now.timeIntervalSince($0) >= interval }) ?? true {
            lastReport = now
            return true
        }
        return false
    }
}

/// Sizes and times as people say them: decimal units, like Finder.
public enum ByteText {
    public static func format(_ bytes: Int64) -> String {
        let b = Double(bytes)
        if b >= 1e9 { return String(format: "%.1f GB", b / 1e9) }
        if b >= 1e6 { return String(format: "%.0f MB", b / 1e6) }
        return String(format: "%.0f KB", max(1, (b / 1e3).rounded(.up)))
    }

    public static func remaining(seconds: Double) -> String {
        guard seconds.isFinite else { return "" }
        if seconds < 60 { return "less than a minute left" }
        if seconds < 5400 { return "about \(Int((seconds / 60).rounded(.up))) min left" }
        return "about \(Int((seconds / 3600).rounded())) h left"
    }
}
