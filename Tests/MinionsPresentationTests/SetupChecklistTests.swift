import Foundation
import MinionsEngine
import Testing

@testable import MinionsPresentation

// p6-firstrun (OP-001): the first-run checklist. Each check reads the Mac's real state; each one
// that needs attention offers the one action that fixes it. Only the model is required.

private let model = SetupFacts.ModelInfo(
    id: "Qwen-test",
    revision: "abcdef1234567",
    totalBytes: 5_000_000_000
)

private func facts(
    _ status: ModelStatus?,
    defaultModel: String? = nil,
    download: ModelDownload = .idle,
    container: ContainerSetup? = .ready(version: "1.0")
) -> SetupFacts {
    SetupFacts(
        model: model,
        modelStatus: status,
        defaultModel: defaultModel,
        download: download,
        container: container
    )
}

private func check(_ list: SetupChecklist, _ id: SetupCheck.ID) -> SetupCheck {
    // swift-format-ignore: NeverForceUnwrap
    list.checks.first { $0.id == id }!
}

@Suite struct SetupChecklistTests {
    @Test func aFreshMacOffersTheDownloadAndCannotFinish() {
        let list = SetupChecklist(facts(.absent, container: .notInstalled))
        let m = check(list, .model)
        #expect(!m.ok && m.required)
        #expect(m.action == .downloadModel && m.actionLabel == "Download Model")
        #expect(m.detail.contains("5.0 GB"))
        #expect(!list.canFinish)
        #expect(list.finishLabel == "Download the model to continue")
    }

    @Test func aPartialDownloadResumes() {
        let m = check(SetupChecklist(facts(.partial(bytes: 1_200_000_000, of: 5_000_000_000))), .model)
        #expect(m.action == .downloadModel && m.actionLabel == "Resume Download")
        #expect(m.detail.contains("1.2 GB of 5.0 GB"))
    }

    @Test func aRunningDownloadShowsProgressAndCanPause() {
        let progress = DownloadProgress(
            path: "model.safetensors",
            doneBytes: 2_500_000_000,
            totalBytes: 5_000_000_000
        )
        let m = check(
            SetupChecklist(facts(.partial(bytes: 1, of: 2), download: .running(progress, rate: 25_000_000))),
            .model
        )
        #expect(m.working && !m.ok)
        #expect(m.action == .pauseDownload && m.actionLabel == "Pause")
        #expect(m.detail.contains("2.5 GB of 5.0 GB (50%)"))
        #expect(m.detail.contains("25 MB/s"))
        #expect(m.detail.contains("about 2 min left"))
        #expect(m.progress == 0.5)
        #expect(
            SetupChecklist(facts(.absent, download: .running(progress, rate: nil))).finishLabel
                == "Downloading the model…"
        )
    }

    @Test func checkingFilesBeforeTheFirstByteSaysSo() {
        let m = check(SetupChecklist(facts(.unrecorded, download: .running(nil, rate: nil))), .model)
        #expect(m.working && m.detail.hasPrefix("Checking"))
        let loaded = SetupChecklist(
            facts(.unrecorded, defaultModel: "Qwen-test", download: .running(nil, rate: nil))
        )
        #expect(loaded.canFinish, "a model already loaded keeps Finish on while its files are checked")
        #expect(m.progress == nil)
    }

    @Test func aFailedDownloadSaysWhyAndRetries() {
        let m = check(
            SetupChecklist(facts(.partial(bytes: 1, of: 2), download: .failed("No internet."))),
            .model
        )
        #expect(m.detail.hasPrefix("No internet."))
        #expect(m.detail.contains("picks up where it stopped"))
        #expect(m.action == .downloadModel && m.actionLabel == "Try Again")
    }

    @Test func anInstalledModelIsReadyWithoutARelaunch() {
        let list = SetupChecklist(facts(.installed, defaultModel: "Qwen-test"))
        let m = check(list, .model)
        #expect(m.ok && m.action == nil)
        #expect(m.detail.contains("loads when a task first needs it"))
        #expect(list.canFinish)
        let other = check(SetupChecklist(facts(.installed, defaultModel: "Big")), .model)
        #expect(other.ok && other.detail.contains("Tasks use Big, the default model"))
    }

    @Test func installedAndLoadedIsDoneAndFinishes() {
        let list = SetupChecklist(facts(.installed, defaultModel: "Qwen-test", container: .notInstalled))
        let m = check(list, .model)
        #expect(m.ok && m.action == nil)
        #expect(list.canFinish, "the container steps are optional")
        #expect(list.finishLabel == "Start Using MLX-Minions")
    }

    @Test func anotherLoadedModelCountsAsReady() {
        let m = check(SetupChecklist(facts(.absent, defaultModel: "My-Model")), .model)
        #expect(m.ok && m.detail.contains("Tasks use My-Model"))
        #expect(m.action == .downloadModel, "offered, not required")
    }

    @Test func otherStatesExplainWhatTheActionDoes() {
        let damaged = check(SetupChecklist(facts(.damaged)), .model)
        #expect(damaged.actionLabel == "Repair" && damaged.detail.contains("Trash"))
        let old = check(SetupChecklist(facts(.otherRevision("0123456789abc"))), .model)
        #expect(
            old.actionLabel == "Update Model" && old.detail.contains("0123456")
                && old.detail.contains("abcdef1")
        )
        let copied = check(SetupChecklist(facts(.unrecorded)), .model)
        #expect(copied.actionLabel == "Check and Use" && copied.action == .downloadModel)
        let copiedAndLoaded = check(SetupChecklist(facts(.unrecorded, defaultModel: "Qwen-test")), .model)
        #expect(copiedAndLoaded.ok && copiedAndLoaded.detail.hasPrefix("Qwen-test is in use from a folder"))
        let unreadable = check(SetupChecklist(facts(nil)), .model)
        #expect(!unreadable.ok && unreadable.action == nil)
    }

    @Test func containerStepsFollowTheFirstMissingPiece() {
        let none = SetupChecklist(facts(.absent, container: .notInstalled))
        #expect(check(none, .containerTool).action == .openInstaller)
        #expect(check(none, .containerService).action == nil, "nothing to start without the tool")
        #expect(check(none, .sandboxImage).action == nil)
        #expect(!check(none, .containerTool).required)

        let stopped = SetupChecklist(facts(.absent, container: .serviceStopped(version: "0.9")))
        #expect(check(stopped, .containerTool).ok)
        #expect(check(stopped, .containerService).action == .startService)
        #expect(check(stopped, .sandboxImage).action == nil)

        let noImage = SetupChecklist(facts(.absent, container: .imageMissing(version: "0.9")))
        #expect(check(noImage, .containerService).ok)
        #expect(check(noImage, .sandboxImage).action == .downloadImage)

        let ready = SetupChecklist(facts(.absent))
        #expect([.containerTool, .containerService, .sandboxImage].allSatisfy { check(ready, $0).ok })
    }

    @Test func containerStillBeingCheckedIsNeitherDoneNorActionable() {
        let list = SetupChecklist(facts(.absent, container: nil))
        let tool = check(list, .containerTool)
        #expect(!tool.ok && tool.working && tool.action == nil)
    }

    @Test func aStepInFlightShowsWorkingAndItsLastErrorOtherwise() {
        var f = facts(.absent, container: .serviceStopped(version: "1"))
        f.working = .containerService
        let busy = check(SetupChecklist(f), .containerService)
        #expect(busy.working && busy.action == nil)
        f.working = nil
        f.problems[.containerService] = "It timed out."
        let failed = check(SetupChecklist(f), .containerService)
        #expect(failed.detail.hasPrefix("It timed out.") && failed.action == .startService)
    }
}

@Suite struct DownloadMeterTests {
    @Test func rateIsOverTheRecentWindowAndIgnoresStaleSamples() {
        var meter = DownloadMeter(window: 5)
        let t0 = Date(timeIntervalSince1970: 0)
        meter.record(bytes: 0, at: t0)
        #expect(meter.rate == nil, "one sample has no rate")
        meter.record(bytes: 10_000_000, at: t0.addingTimeInterval(1))
        #expect(meter.rate == 10_000_000)
        meter.record(bytes: 5_000_000, at: t0.addingTimeInterval(2))
        #expect(meter.rate == 10_000_000, "an out-of-order smaller sample is ignored")
        meter.record(bytes: 100_000_000, at: t0.addingTimeInterval(10))
        meter.record(bytes: 120_000_000, at: t0.addingTimeInterval(11))
        #expect(meter.rate == 20_000_000, "samples older than the window are dropped")
    }

    @Test func throttleReportsAtMostEveryIntervalAndAlwaysTheEnd() {
        var meter = DownloadMeter(window: 5, interval: 0.25)
        let t0 = Date(timeIntervalSince1970: 0)
        do {
            let r = meter.shouldReport(done: 1, total: 10, at: t0)
            #expect(r)
        }
        do {
            let r = meter.shouldReport(done: 2, total: 10, at: t0.addingTimeInterval(0.1))
            #expect(!r)
        }
        do {
            let r = meter.shouldReport(done: 3, total: 10, at: t0.addingTimeInterval(0.3))
            #expect(r)
        }
        do {
            let r = meter.shouldReport(done: 10, total: 10, at: t0.addingTimeInterval(0.31))
            #expect(r)
        }
    }

    @Test func bytesAndTimesReadNaturally() {
        #expect(ByteText.format(5_136_694_595) == "5.1 GB")
        #expect(ByteText.format(19_989_343) == "20 MB")
        #expect(ByteText.format(919) == "1 KB")
        #expect(ByteText.remaining(seconds: 30) == "less than a minute left")
        #expect(ByteText.remaining(seconds: 90) == "about 2 min left")
        #expect(ByteText.remaining(seconds: 7200) == "about 2 h left")
    }
}
