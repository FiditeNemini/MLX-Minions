import Foundation
import Testing

@testable import MinionsEngine

// RT-007, plan risk 3: a model loads only if it fits the GPU's working set beside the models
// already loaded; the least recently used go first; a model too big for the Mac is refused.

private let gb: Int64 = 1_000_000_000
private func at(_ s: TimeInterval) -> Date { Date(timeIntervalSince1970: s) }

@Suite struct ModelAdmissionTests {
    @Test func aModelThatFitsLoadsBesideTheOthers() {
        let plan = ModelAdmission.plan(
            bytes: 5 * gb,
            budget: 140 * gb,
            resident: [.init(id: "a", bytes: 70 * gb, lastUsed: at(1))]
        )
        #expect(plan == .fits)
    }

    @Test func theLeastRecentlyUsedMakeRoomUntilItFits() {
        let resident: [ModelAdmission.Resident] = [
            .init(id: "old", bytes: 40 * gb, lastUsed: at(1)),
            .init(id: "new", bytes: 40 * gb, lastUsed: at(9)),
            .init(id: "mid", bytes: 40 * gb, lastUsed: at(5)),
        ]
        // 120 GB + headroom resident; 60 GB more needs two to go, oldest first.
        #expect(
            ModelAdmission.plan(bytes: 60 * gb, budget: 140 * gb, resident: resident)
                == .evict(["old", "mid"])
        )
    }

    @Test func aModelTooBigForTheMacIsRefusedAndNothingIsUnloaded() {
        let plan = ModelAdmission.plan(
            bytes: 150 * gb,
            budget: 140 * gb,
            resident: [.init(id: "a", bytes: 5 * gb, lastUsed: at(1))]
        )
        #expect(plan == .tooLarge(need: ModelAdmission.footprint(150 * gb), budget: 140 * gb))
    }

    @Test func headroomCoversTheWorkingMemoryOfAGeneration() {
        #expect(ModelAdmission.footprint(5 * gb) == 5 * gb + (1 << 30))
        #expect(ModelAdmission.footprint(128 * gb) == 128 * gb + 128 * gb / 10)
    }

    @Test func idleModelsAreThoseUnusedForLongerThanTheLimit() {
        let resident: [ModelAdmission.Resident] = [
            .init(id: "a", bytes: 1, lastUsed: at(0)), .init(id: "b", bytes: 1, lastUsed: at(3000)),
        ]
        #expect(ModelAdmission.idle(resident, now: at(3600), after: .seconds(1800)) == ["a"])
        #expect(ModelAdmission.idle(resident, now: at(3600), after: nil).isEmpty, "never unload")
    }
}

@Suite struct ModelAdmissionBusyTests {
    @Test func aGeneratingModelIsNeverUnloaded() {
        let resident: [ModelAdmission.Resident] = [
            .init(id: "busyOld", bytes: 40 * gb, lastUsed: at(1), busy: true),
            .init(id: "idle", bytes: 40 * gb, lastUsed: at(5)),
            .init(id: "busyNew", bytes: 40 * gb, lastUsed: at(9), busy: true),
        ]
        // Needs one 40 GB model out: the idle one goes, though busyOld is older.
        #expect(ModelAdmission.plan(bytes: 40 * gb, budget: 140 * gb, resident: resident) == .evict(["idle"]))
        // Needs two out, but only one is idle: wait for a generation to end.
        #expect(ModelAdmission.plan(bytes: 80 * gb, budget: 140 * gb, resident: resident) == .wait)
        #expect(ModelAdmission.idle(resident, now: at(10_000), after: .seconds(60)) == ["idle"])
    }
}
