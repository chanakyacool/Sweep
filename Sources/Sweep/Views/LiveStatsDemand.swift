import AppKit
import SwiftUI

extension View {
    /// Keeps live system sampling running for `consumer` while this view is on screen in a visible window.
    /// Closing, miniaturising, hiding or fully covering the window pauses it.
    func liveStats(_ stats: SystemStats, as consumer: SystemStats.Consumer) -> some View {
        modifier(LiveStatsDemand(stats: stats, consumer: consumer))
    }
}

private struct LiveStatsDemand: ViewModifier {
    let stats: SystemStats
    let consumer: SystemStats.Consumer
    @State private var onScreen = false
    @State private var windowVisible = false

    func body(content: Content) -> some View {
        content
            .background(WindowVisibilityReader { windowVisible = $0 })
            .onAppear { onScreen = true; update() }
            .onDisappear { onScreen = false; update() }
            .onChange(of: windowVisible) { update() }
    }

    private func update() {
        if onScreen && windowVisible { stats.acquire(consumer) } else { stats.release(consumer) }
    }
}

/// Reports whether the window hosting it can currently be seen.
private struct WindowVisibilityReader: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> ObservingView {
        let view = ObservingView()
        view.changed = changed
        return view
    }

    func updateNSView(_ view: ObservingView, context: Context) {
        view.changed = changed
    }

    final class ObservingView: NSView {
        var changed: ((Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []
        private var reported: Bool?
        /// Snapshots are captured whether or not the window is covered by others.
        private static let alwaysVisible = CommandLine.arguments.contains("--snapshot")

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            if let window {
                let names: [Notification.Name] = [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                                                  NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification]
                observers = names.map { name in
                    NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                        MainActor.assumeIsolated { self?.evaluate(closing: note.name == NSWindow.willCloseNotification) }
                    }
                }
            }
            // Let the window finish ordering in before reading its state.
            DispatchQueue.main.async { [weak self] in self?.evaluate() }
        }

        private func evaluate(closing: Bool = false) {
            guard let window else { return report(false) }
            if Self.alwaysVisible { return report(true) }
            report(!closing && window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible))
        }

        private func report(_ visible: Bool) {
            guard visible != reported else { return }
            reported = visible
            changed?(visible)
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}
