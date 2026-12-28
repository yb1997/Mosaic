import AppKit

/// Opens the system color panel for one tile and uses the color as the
/// wallpaper. Dragging through the panel sends many colors, so only the one
/// held for a moment is applied.
@MainActor
final class SolidColorPanel: NSObject {
    static let shared = SolidColorPanel()

    private var target: (store: WallpaperStore, slot: Slot, display: Display)?
    private var pending: Task<Void, Never>?
    private var closeObserver: NSObjectProtocol?

    func open(store: WallpaperStore, slot: Slot, display: Display) {
        pending?.cancel()
        target = (store, slot, display)
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        panel.isContinuous = true
        panel.title = "\(slot.title) Color – \(display.name)"
        panel.setTarget(self)
        panel.setAction(#selector(colorChanged(_:)))
        if closeObserver == nil {
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: panel, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.panelClosed() }
            }
        }
        AppActivation.begin()
        panel.orderFront(nil)
        Task { await AppActivation.keepInFront { panel } }
    }

    @objc private func colorChanged(_ sender: NSColorPanel) {
        let color = sender.color
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, let target = self.target else { return }
            target.store.setColor(color, slot: target.slot, display: target.display)
        }
    }

    private func panelClosed() {
        // A color still waiting is kept: closing the panel right after picking shouldn't lose it.
        NSColorPanel.shared.setTarget(nil)
        NSColorPanel.shared.setAction(nil)
        DispatchQueue.main.async {
            MainActor.assumeIsolated { AppActivation.endIfIdle() }
        }
    }
}
