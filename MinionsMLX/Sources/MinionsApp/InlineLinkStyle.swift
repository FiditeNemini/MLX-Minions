import SwiftUI

/// A link inside text (a task's name, "from this task"): drawn in the theme's accent, underlined
/// on hover, with the pointing-hand cursor, so it never reads as plain text (UAT 23 Nov). Actions
/// that open another window, tab or Finder use bordered buttons instead (Apple HIG: push buttons
/// for actions, links for navigation within content).
struct InlineLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Hovering { hovering in
            configuration.label
                .foregroundStyle(.tint)
                .underline(hovering)
                .opacity(configuration.isPressed ? 0.6 : 1)
                .contentShape(Rectangle())
        }
        .pointerStyle(.link)
    }

    private struct Hovering<Content: View>: View {
        @State private var hovering = false
        let content: (Bool) -> Content
        init(@ViewBuilder _ content: @escaping (Bool) -> Content) { self.content = content }
        var body: some View { content(hovering).onHover { hovering = $0 } }
    }
}

extension ButtonStyle where Self == InlineLinkStyle {
    static var inlineLink: InlineLinkStyle { InlineLinkStyle() }
}
