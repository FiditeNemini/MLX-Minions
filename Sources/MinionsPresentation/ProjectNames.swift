import Foundation
import MinionsCore

/// D-125 (user 5 Dec: "so users don't accidentally make 2 project names for the same one").
/// Projects are labels on tasks; these rules keep one label per project wherever a name is typed.
/// - Spellings that differ only in case, accents, spacing or punctuation are the same project:
///   the existing spelling is used.
/// - A near miss (a typo, a plural) is offered as "did you mean", never changed silently.
/// - Numbers must match ("Book 2" and "Book 3" are different projects), and short names only
///   match exactly ("Infra" and "Intra").
public enum ProjectNames {
    public enum Resolution: Equatable, Sendable {
        /// No project (blank).
        case none
        /// The same project as this existing one; use its spelling.
        case existing(String)
        /// A new name (trimmed) that is close to these existing projects.
        case similar(String, [String])
        /// A new project (trimmed).
        case new(String)

        /// The name to file under if the user goes ahead as typed.
        public var name: String? {
            switch self {
            case .none: nil
            case .existing(let name), .similar(let name, _), .new(let name): name
            }
        }
    }

    /// What `typed` means among the `existing` project names.
    public static func resolve(_ typed: String?, among existing: [String]) -> Resolution {
        let trimmed = (typed ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none }
        let wanted = key(trimmed)
        if let same = existing.first(where: { $0 == trimmed }) ?? existing.first(where: { key($0) == wanted })
        {
            return .existing(same)
        }
        let close = existing.filter { isNearMiss(wanted, key($0)) }
        return close.isEmpty ? .new(trimmed) : .similar(trimmed, close.sorted(by: ordered))
    }

    /// Groups of existing names that look like one project (two or more each), for Manage Projects.
    public static func likelyDuplicates(_ names: [String]) -> [[String]] {
        let names = Array(Set(names))
        var parent = Array(names.indices)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { i = parent[i] }
            return i
        }
        let keys = names.map(key)
        for a in names.indices {
            for b in names.indices where b > a {
                if keys[a] == keys[b] || isNearMiss(keys[a], keys[b]) { parent[root(b)] = root(a) }
            }
        }
        let groups = Dictionary(grouping: names.indices, by: root).values
            .filter { $0.count > 1 }
            .map { $0.map { names[$0] }.sorted(by: ordered) }
        return groups.sorted { ordered($0[0], $1[0]) }
    }

    /// The spelling to keep when merging `names`: the one most tasks use (then the first by name).
    public static func keeper(of names: [String], counts: [String: Int]) -> String? {
        // `max(by:)` keeps the first of equal elements, so ties go to the first by name.
        names.sorted(by: ordered).max { (counts[$0] ?? 0) < (counts[$1] ?? 0) }
    }

    /// Case-, accent-, space- and punctuation-free form: letters and digits only.
    static func key(_ name: String) -> String {
        let folded = name.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: nil
        )
        return String(
            String.UnicodeScalarView(folded.unicodeScalars.filter(CharacterSet.alphanumerics.contains))
        )
    }

    private static func isNearMiss(_ a: String, _ b: String) -> Bool {
        guard a != b, a.filter(\.isNumber) == b.filter(\.isNumber) else { return false }
        let shorter = min(a.count, b.count)
        let allowed = shorter < 6 ? 0 : shorter <= 12 ? 1 : 2
        guard allowed > 0, abs(a.count - b.count) <= allowed else { return false }
        return distance(a, b, limit: allowed) <= allowed
    }

    /// Edit distance (insert, delete, substitute), stopping early past `limit`.
    private static func distance(_ a: String, _ b: String, limit: Int) -> Int {
        let a = Array(a)
        let b = Array(b)
        var row = Array(0...b.count)
        for i in 1...a.count {
            var previous = row[0]
            row[0] = i
            var best = row[0]
            for j in 1...b.count {
                let saved = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (a[i - 1] == b[j - 1] ? 0 : 1))
                previous = saved
                best = min(best, row[j])
            }
            if best > limit { return best }
        }
        return row[b.count]
    }

    private static func ordered(_ a: String, _ b: String) -> Bool {
        let (x, y) = (a.lowercased(), b.lowercased())
        return x == y ? a < b : x < y
    }
}
