import AppKit
import SwiftUI

/// UAT 1 Dec: a two-pane split whose leading width is the user's, kept across selections and
/// launches. HSplitView re-split from the panes' ideal widths whenever the trailing pane was
/// replaced (a new task's thread), so the divider jumped.
struct ResizableSplit<Leading: View, Trailing: View>: View {
    @AppStorage private var width: Double
    let range: ClosedRange<Double>
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing
    @State private var dragStart: Double?

    init(
        key: String,
        defaultWidth: Double,
        range: ClosedRange<Double>,
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        _width = AppStorage(wrappedValue: defaultWidth, key)
        self.range = range
        self.leading = leading
        self.trailing = trailing
    }

    var body: some View {
        GeometryReader { proxy in
            // Leave the trailing pane at least 420 points.
            let upper = max(range.lowerBound, min(range.upperBound, proxy.size.width - 420))
            let shown = min(max(width, range.lowerBound), upper)
            HStack(spacing: 0) {
                leading().frame(width: shown)
                divider(current: shown, upper: upper)
                trailing().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func divider(current: Double, upper: Double) -> some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1)
            .padding(.horizontal, 3)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { drag in
                        let start = dragStart ?? current
                        dragStart = start
                        width = min(max(start + drag.translation.width, range.lowerBound), upper)
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .accessibilityLabel("Resize the list")
            .tweakTag("split.divider")
    }
}
