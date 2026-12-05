import AppKit
import SwiftUI
import BounceCore

/// Floating banner for mirrored app notifications. Auto-hides.
final class NotificationPanel {
    private let panel: NSPanel
    private let hosting: NSHostingView<NotificationView>
    private var hideTimer: Timer?

    init() {
        let initial = NotificationView(
            item: AppNotification(app: "", packageName: "", title: "", body: ""),
            onDismiss: {},
            onCopy: {}
        )
        hosting = NSHostingView(rootView: initial)
        hosting.frame = NSRect(x: 0, y: 0, width: 404, height: 176)
        hosting.autoresizingMask = [.width, .height]

        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 404, height: 176),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false  // the card draws its own shadow; a window shadow traces the clear area
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = hosting
    }

    func show(item: AppNotification, onDismiss: @escaping () -> Void, onCopy: @escaping () -> Void) {
        hosting.rootView = NotificationView(item: item, onDismiss: onDismiss, onCopy: onCopy)
        position()
        panel.orderFrontRegardless()
        hideTimer?.invalidate()
        let timer = Timer(timeInterval: 7, repeats: false) { [weak self] _ in
            self?.hide()
        }
        RunLoop.main.add(timer, forMode: .common)
        hideTimer = timer
    }

    func hide() {
        hideTimer?.invalidate()
        hideTimer = nil
        panel.orderOut(nil)
    }

    private func position() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.screens.first
            ?? NSScreen.main
        guard let screen else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(
            NSPoint(
                x: visible.maxX - size.width - 24,
                y: visible.maxY - size.height - 12
            )
        )
    }
}
