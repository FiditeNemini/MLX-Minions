import Foundation

/// Which models may stay in memory (RT-007, plan risk 3). Pure: the MLX library asks it before
/// each load and on its idle timer. A model's footprint is its weights plus working memory for a
/// generation (the larger of 1 GiB or 10%), measured against the GPU's recommended working set.
public enum ModelAdmission {
    public struct Resident: Sendable, Equatable {
        public var id: String
        public var bytes: Int64
        public var lastUsed: Date
        /// Generating now: never unloaded.
        public var busy: Bool

        public init(id: String, bytes: Int64, lastUsed: Date, busy: Bool = false) {
            self.id = id
            self.bytes = bytes
            self.lastUsed = lastUsed
            self.busy = busy
        }
    }

    public enum Plan: Sendable, Equatable {
        case fits
        /// Unload these first (least recently used first), then load.
        case evict([String])
        /// Never fits on this Mac, even alone.
        case tooLarge(need: Int64, budget: Int64)
        /// Fits only once models that are generating now finish: try again then.
        case wait
    }

    public static func footprint(_ bytes: Int64) -> Int64 { bytes + max(1 << 30, bytes / 10) }

    public static func plan(bytes: Int64, budget: Int64, resident: [Resident]) -> Plan {
        let need = footprint(bytes)
        guard need <= budget else { return .tooLarge(need: need, budget: budget) }
        var used = resident.reduce(Int64(0)) { $0 + footprint($1.bytes) }
        if used + need <= budget { return .fits }
        var evicted: [String] = []
        for model in resident.filter({ !$0.busy }).sorted(by: { $0.lastUsed < $1.lastUsed }) {
            evicted.append(model.id)
            used -= footprint(model.bytes)
            if used + need <= budget { return .evict(evicted) }
        }
        return .wait
    }

    /// Models unused for longer than `after`; none when `after` is nil (keep until room is needed).
    public static func idle(_ resident: [Resident], now: Date, after: Duration?) -> [String] {
        guard let after else { return [] }
        let seconds = Double(after.components.seconds) + Double(after.components.attoseconds) / 1e18
        return resident.filter { !$0.busy && now.timeIntervalSince($0.lastUsed) > seconds }.map(\.id)
    }
}
