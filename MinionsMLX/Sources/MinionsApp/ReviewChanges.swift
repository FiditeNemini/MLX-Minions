import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI

/// ST-002 in the thread: what a stopped task changed in its copy of the workspace folder, shown
/// under the thread with a Review button. Nothing reaches the folder until the user picks files
/// in the review and applies them.
struct ChangesCard: View {
    @Environment(AppModel.self) private var model
    let task: TaskRecord
    @State private var review: ChangeReview?
    @State private var reviewing = false

    var body: some View {
        // Not a bare Group: with nothing in it (before the first load) it never appears, and its
        // `.task` would never run.
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
            if let review, !review.files.isEmpty {
                let waiting = review.files.filter { !$0.applied }.count
                HStack(spacing: 10) {
                    Image(systemName: "doc.badge.ellipsis").font(.title3).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(review.files.count) changed file\(review.files.count == 1 ? "" : "s")")
                            .font(.body.weight(.medium))
                        Text(
                            waiting == 0
                                ? "All applied to \(task.workspace?.lastPathComponent ?? "the folder")."
                                : "\(waiting) waiting for your review. Nothing has been written to your folder."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(waiting == 0 ? "Show Changes" : "Review Changes…") { reviewing = true }
                        .accessibilityIdentifier("tasks.thread.reviewChanges")
                }
                .padding(12)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                .tweakTag("tasks.thread.changes")
            }
        }
        .task(id: model.revisions[task.id, default: 0]) { await load() }
        .sheet(
            isPresented: $reviewing,
            onDismiss: { Task { await load() } },
            content: {
                if let review {
                    ReviewChangesSheet(task: task, initial: review)
                        .environment(model)
                }
            }
        )
    }

    private func load() async {
        guard task.workspace != nil, task.state != .queued, task.state != .running else {
            review = nil
            return
        }
        review = await model.changes(of: task.id)
    }
}

/// The review: every changed file with its diff; the user ticks the ones to apply.
struct ReviewChangesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let task: TaskRecord
    @State private var selection: ReviewSelection
    @State private var focused: String?
    @State private var busy = false
    @State private var outcome: String?

    init(task: TaskRecord, initial: ChangeReview) {
        self.task = task
        _selection = State(initialValue: ReviewSelection(initial))
        _focused = State(initialValue: initial.files.first?.path)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Review Changes").font(.title2.weight(.semibold))
                    Text("Into \(task.workspace?.path ?? "the workspace folder")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button("Select All Waiting") { selection.selectAllWaiting() }
                    .disabled(selection.waiting.isEmpty)
                Button("Clear") { selection.clear() }
                    .disabled(selection.selected.isEmpty)
            }
            .padding(16)
            Divider()
            ResizableSplit(key: "review.listWidth", defaultWidth: 280, range: 240...560) {
                List(selection.review.files, id: \.path, selection: $focused) { file in
                    FileRow(file: file, chosen: selection.selected.contains(file.path)) {
                        selection.toggle(file.path)
                    }
                    .tag(file.path)
                }
                .accessibilityIdentifier("review.files")
                .tweakTag("review.files")
            } trailing: {
                Group {
                    if let file = selection.review.files.first(where: { $0.path == focused }) {
                        DiffView(file: file)
                    } else {
                        ContentUnavailableView("Select a File", systemImage: "doc.text.magnifyingglass")
                    }
                }
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                ForEach(selection.review.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(
                        .orange
                    )
                }
                if let outcome {
                    Text(outcome).font(.callout).accessibilityIdentifier("review.outcome")
                }
                HStack {
                    Text("A file you changed since the task copied it is a conflict and is left as it is.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button(selection.applyTitle) { apply() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!selection.canApply || busy)
                        .accessibilityIdentifier("review.apply")
                }
            }
            .padding(16)
            .tweakTag("review.footer")
        }
        .frame(minWidth: 820, minHeight: 520)
        .tweakTag("review.page")
    }

    private func apply() {
        busy = true
        let paths = selection.orderedSelection
        let revision = selection.review.revision
        Task {
            let result = await model.applyChanges(task.id, revision: revision, paths: paths)
            outcome = result.message
            if let fresh = await model.changes(of: task.id) { selection.update(fresh) }
            busy = false
        }
    }
}

private struct FileRow: View {
    let file: ChangeFile
    let chosen: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if file.applied {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary)
                    .help("Applied")
            } else {
                Toggle("Apply", isOn: Binding(get: { chosen }, set: { _ in toggle() }))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .accessibilityIdentifier("review.choose.\(file.path)")
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(file.path).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                Text(file.applied ? "\(ChangeKind(file).title) · applied" : ChangeKind(file).title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .tweakTag("review.file")
    }
}

/// One file's diff: removed and added lines marked, with line numbers.
private struct DiffView: View {
    let file: ChangeFile

    var body: some View {
        let diff = FileDiff(before: file.before, after: file.after)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(file.path).font(.callout.monospaced().weight(.medium))
                Spacer()
                Text("+\(diff.added) −\(diff.removed)").font(.caption.monospacedDigit()).foregroundStyle(
                    .secondary
                )
            }
            .padding(10)
            Divider()
            if let summary = diff.summary {
                ContentUnavailableView(summary, systemImage: "doc.text")
            } else if diff.lines.isEmpty {
                ContentUnavailableView("No Line Changes", systemImage: "equal")
            } else {
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(diff.lines) { line in
                            DiffLineView(line: line)
                        }
                    }
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .defaultScrollAnchor(.topLeading)
                .accessibilityIdentifier("review.diff")
            }
        }
        .tweakTag("review.diff")
    }
}

private struct DiffLineView: View {
    let line: DiffLine

    var body: some View {
        HStack(spacing: 0) {
            Text(line.oldNumber.map(String.init) ?? "")
                .frame(width: 44, alignment: .trailing)
                .foregroundStyle(.tertiary)
            Text(line.newNumber.map(String.init) ?? "")
                .frame(width: 44, alignment: .trailing)
                .foregroundStyle(.tertiary)
            Text(mark).frame(width: 22).foregroundStyle(markStyle)
            Text(verbatim: line.kind == .hunk ? "line \(line.text)" : line.text)
                .foregroundStyle(line.kind == .hunk ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .fixedSize()
            Spacer(minLength: 0)
        }
        .font(.caption.monospaced())
        .padding(.vertical, 1)
        .padding(.trailing, 12)
        .background(background)
        .textSelection(.enabled)
    }

    private var mark: String {
        switch line.kind {
        case .hunk: "@@"
        case .context: ""
        case .added: "+"
        case .removed: "−"
        }
    }

    private var markStyle: AnyShapeStyle {
        switch line.kind {
        case .added: AnyShapeStyle(.green)
        case .removed: AnyShapeStyle(.red)
        default: AnyShapeStyle(.secondary)
        }
    }

    private var background: AnyShapeStyle {
        switch line.kind {
        case .added: AnyShapeStyle(.green.opacity(0.12))
        case .removed: AnyShapeStyle(.red.opacity(0.12))
        case .hunk: AnyShapeStyle(.quaternary.opacity(0.5))
        case .context: AnyShapeStyle(.clear)
        }
    }
}
