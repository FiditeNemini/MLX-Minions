import AppKit
import SwiftUI

/// Makes the window this view sits in resizable from its edges and corners (UAT 24 Nov).
/// SwiftUI's Settings window has no `.resizable` style, and SwiftUI puts its own style mask back
/// after it lays the window out (seen: inserted at open, gone a second later), so the style is
/// re-applied whenever the window updates and it's missing. The content's min frame still sets
/// how small the window goes.
struct ResizableWindow: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ view: NSView, context: Context) { (view as? Probe)?.apply() }

    private final class Probe: NSView {
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Leaving a window (nil) removes the observer; joining one adds it.
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window else { return }
            apply()
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didUpdateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            }
        }

        func apply() {
            guard let window, !window.styleMask.contains(.resizable) else { return }
            window.styleMask.insert(.resizable)
            if ProcessInfo.processInfo.environment["MINIONS_DEBUG_WINDOW"] != nil {
                FileHandle.standardError.write(Data("resizable re-applied to \(window.title)\n".utf8))
            }
        }
    }
}

extension View {
    /// See `ResizableWindow`.
    func resizableWindow() -> some View { background(ResizableWindow().frame(width: 0, height: 0)) }
}
