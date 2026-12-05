import AppKit
import SwiftUI
import BounceCore

/// Floating, always-on-top alert that appears when the phone starts ringing.
final class IncomingCallPanel {
    private let panel: NSPanel
    private let hosting: NSHostingView<IncomingCallView>

    init() {
        let initial = IncomingCallView(
            call: CallRecord(number: "", state: .ringing, transport: "usb"),
            device: nil,
            phoneCount: 1,
            onDismiss: {},
            onCopy: {},
            onAnswer: {},
            onDecline: {}
        )
        hosting = NSHostingView(rootView: initial)
        hosting.frame = NSRect(x: 0, y: 0, width: 404, height: 214)
        hosting.autoresizingMask = [.width, .height]

        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 404, height: 214),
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
        device: DeviceInfo?,
        phoneCount: Int,
        onDismiss: @escaping () -> Void,
        onCopy: @escaping () -> Void,
        onAnswer: @escaping () -> Void,
        onDecline: @escaping () -> Void
    ) {
        hosting.rootView = IncomingCallView(
            call: call,
            device: device,
            phoneCount: phoneCount,
            onDismiss: onDismiss,
            onCopy: onCopy,
            onAnswer: onAnswer,
            onDecline: onDecline
        )
        position()
        panel.orderFrontRegardless()
    }

    func hide() {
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
        let origin = NSPoint(
            x: visible.maxX - size.width - 24,
            y: visible.maxY - size.height - 12
        )
        panel.setFrameOrigin(origin)
    }
}
