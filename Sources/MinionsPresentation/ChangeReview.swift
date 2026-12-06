import Foundation
import MinionsEngine

/// One line of a file diff, or a hunk header.
public struct DiffLine: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable { case hunk, context, added, removed }

    public let id: Int
    public let kind: Kind
    public let text: String
    public let oldNumber: Int?
    public let newNumber: Int?

    /// The line as `task changes --diff` prints it.
    public var rendered: String {
        switch kind {
        case .hunk: "@@ line \(text) @@"
        case .context: "  " + text
        case .added: "+ " + text
        case .removed: "- " + text
        }
    }
}

/// A line diff of one changed file: changed lines with three lines of context around them, in
/// hunks (ST-002). Shared by the app's review and `minions-mlx task changes --diff`.
public struct FileDiff: Equatable, Sendable {
    public static let context = 3
    /// Beyond this many lines a file is summarised instead of compared.
    public static let maxLines = 4_000

    public let lines: [DiffLine]
    public let added: Int
    public let removed: Int
    /// Set instead of `lines` when the file is too long to compare.
    public let summary: String?

    public init(before: String?, after: String?) {
        let old = Self.split(before)
        let new = Self.split(after)
        guard old.count <= Self.maxLines, new.count <= Self.maxLines else {
            lines = []
            added = 0
            removed = 0
            summary = "\(old.count) lines before, \(new.count) after: too long to compare here"
            return
        }
        summary = nil
        var removedAt = Set<Int>()
        var insertedAt = Set<Int>()
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): removedAt.insert(offset)
            case .insert(let offset, _, _): insertedAt.insert(offset)
            }
        }
        added = insertedAt.count
        removed = removedAt.count

        // Every line of both, in order, marked.
        var all: [(kind: DiffLine.Kind, text: String, old: Int?, new: Int?)] = []
        var i = 0
        var j = 0
        while i < old.count || j < new.count {
            if i < old.count, removedAt.contains(i) {
                all.append((.removed, old[i], i + 1, nil))
                i += 1
            } else if j < new.count, insertedAt.contains(j) {
                all.append((.added, new[j], nil, j + 1))
                j += 1
            } else if i < old.count {
                all.append((.context, old[i], i + 1, j + 1))
                i += 1
                j += 1
            } else {
                break
            }
        }
        var shown = Set<Int>()
        for index in all.indices where all[index].kind != .context {
            for near in max(0, index - Self.context)...min(all.count - 1, index + Self.context) {
                shown.insert(near)
            }
        }
        var out: [DiffLine] = []
        var last = -2
        for index in all.indices where shown.contains(index) {
            let line = all[index]
            if index != last + 1 {
                let number = line.old ?? line.new ?? 1
                out.append(
                    DiffLine(id: out.count, kind: .hunk, text: String(number), oldNumber: nil, newNumber: nil)
                )
            }
            out.append(
                DiffLine(
                    id: out.count,
                    kind: line.kind,
                    text: line.text,
                    oldNumber: line.old,
                    newNumber: line.new
                )
            )
            last = index
        }
        lines = out
    }

    private static func split(_ text: String?) -> [String] {
        guard let text, !text.isEmpty else { return [] }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        return lines
    }
}

public enum ChangeKind: Equatable, Sendable {
    case added, modified, deleted

    public init(_ file: ChangeFile) {
        self = file.before == nil ? .added : (file.after == nil ? .deleted : .modified)
    }

    public var title: String {
        switch self {
        case .added: "Added"
        case .modified: "Modified"
        case .deleted: "Deleted"
        }
    }
}

/// The files the user has chosen to apply, for one review revision. Starts empty: each file is
/// reviewed and chosen (ST-002). Only files still waiting can be chosen.
public struct ReviewSelection: Equatable, Sendable {
    public private(set) var review: ChangeReview
    public private(set) var selected: Set<String> = []

    public init(_ review: ChangeReview) { self.review = review }

    public var waiting: [ChangeFile] { review.files.filter { !$0.applied } }

    public var canApply: Bool { !selected.isEmpty }

    /// The selection in the review's order (the order the apply writes in).
    public var orderedSelection: [String] { review.files.map(\.path).filter { selected.contains($0) } }

    public var applyTitle: String {
        switch selected.count {
        case 0: "Apply"
        case 1: "Apply 1 File"
        default: "Apply \(selected.count) Files"
        }
    }

    public mutating func toggle(_ path: String) {
        guard waiting.contains(where: { $0.path == path }) else { return }
        if selected.contains(path) { selected.remove(path) } else { selected.insert(path) }
    }

    public mutating func selectAllWaiting() { selected = Set(waiting.map(\.path)) }

    public mutating func clear() { selected = [] }

    /// A fresh review (after an apply or a reload): keeps only choices that are still waiting.
    public mutating func update(_ next: ChangeReview) {
        review = next
        selected.formIntersection(waiting.map(\.path))
    }
}
