import SwiftUI

/// A text area the user can make taller or shorter by dragging the grip along its bottom edge
/// (UAT 23 Nov: "text areas not being resizable"). One component for every multi-line field, so
/// they look and behave the same on every page.
struct ResizableTextEditor: View {
    @Binding var text: String
    var minHeight: CGFloat = 80
    var maxHeight: CGFloat = 800
    var identifier: String?
    /// UAT 30 Nov: Return submits (when this returns true it was handled); Shift-Return still
    /// inserts a new line. Nil keeps Return as a new line.
    var onReturn: (() -> Bool)?
    @State private var height: CGFloat?
    @State private var dragStart: CGFloat?

    init(
        text: Binding<String>,
        minHeight: CGFloat = 80,
        maxHeight: CGFloat = 800,
        identifier: String? = nil,
        onReturn: (() -> Bool)? = nil
    ) {
        self._text = text
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.identifier = identifier
        self.onReturn = onReturn
    }

    var body: some View {
        let current = height ?? minHeight
        VStack(spacing: 0) {
            TextEditor(text: $text)
                .scrollContentBackground(.hidden)
                .padding(4)
                .frame(height: current)
                .onKeyPress(.return, phases: .down) { press in
                    guard let onReturn, press.modifiers.isEmpty else { return .ignored }
                    return onReturn() ? .handled : .ignored
                }
                .accessibilityIdentifier(identifier ?? "")
            Grip()
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            let start = dragStart ?? current
                            dragStart = start
                            height = min(max(start + value.translation.height, minHeight), maxHeight)
                        }
                        .onEnded { _ in dragStart = nil }
                )
                .pointerStyle(.frameResize(position: .bottom))
                .accessibilityLabel("Resize")
                .accessibilityHint("Drag to make the text area taller or shorter")
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
    }

    private struct Grip: View {
        var body: some View {
            Capsule()
                .fill(.tertiary)
                .frame(width: 36, height: 4)
                .frame(maxWidth: .infinity, minHeight: 12)
                .contentShape(Rectangle())
        }
    }
}
