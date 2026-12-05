import AppKit
import SwiftUI
import BounceCore

/// Floating card shown after a call is missed, with a one-tap call back.
final class MissedCallPanel {
    private let panel: NSPanel
    private let hosting: NSHostingView<MissedCallView>
    private var hideTimer: Timer?

    init() {
        let initial = MissedCallView(
            call: CallRecord(number: "", state: .missed, transport: "usb"),
            onCallBack: {},
            onDismiss: {}
        )
        hosting = NSHostingView(rootView: initial)
        hosting.frame = NSRect(x: 0, y: 0, width: 404, height: 200)
        hosting.autoresizingMask = [.width, .height]

        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 404, height: 200),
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

    func show(
        call: CallRecord,
        onCallBack: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        hosting.rootView = MissedCallView(
            call: call,
            onCallBack: onCallBack,
            onDismiss: onDismiss
        )
        position()
        panel.orderFrontRegardless()
        hideTimer?.invalidate()
        let timer = Timer(timeInterval: 15, repeats: false) { [weak self] _ in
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
