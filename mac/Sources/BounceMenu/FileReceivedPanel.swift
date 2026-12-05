import AppKit
import SwiftUI
import BounceCore

/// Floating "File received" banner with Open and Show in Finder. Auto-hides after 6 s.
/// The file is opened only when the user clicks Open; never automatically.
final class FileReceivedPanel {
    private let panel: NSPanel
    private let hosting: NSHostingView<FileReceivedView>
    private var hideTimer: Timer?

    init() {
        hosting = NSHostingView(rootView: FileReceivedView(name: "", size: 0, device: nil,
                                                           onOpen: {}, onShow: {}, onDismiss: {}))
        hosting.frame = NSRect(x: 0, y: 0, width: 404, height: FileReceivedView.height + 24)
        hosting.autoresizingMask = [.width, .height]

        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 404, height: FileReceivedView.height + 24),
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

    func show(url: URL, transfer: FileTransfer, device: String?) {
        hosting.rootView = FileReceivedView(
            name: url.lastPathComponent,
            size: transfer.size,
            device: device,
            onOpen: { [weak self] in
                self?.hide()
                NSWorkspace.shared.open(url)
            },
            onShow: { [weak self] in
                self?.hide()
                NSWorkspace.shared.activateFileViewerSelecting([url])
            },
            onDismiss: { [weak self] in self?.hide() }
        )
        position()
        panel.orderFrontRegardless()
        hideTimer?.invalidate()
        let timer = Timer(timeInterval: 6, repeats: false) { [weak self] _ in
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
        panel.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 24, y: visible.maxY - size.height - 12))
    }
}

struct FileReceivedView: View {
    static let height: CGFloat = 128
    let name: String
    let size: Int64
    let device: String?
    let onOpen: () -> Void
    let onShow: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "tray.and.arrow.down.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .background(.white.opacity(0.14), in: Circle())
                Text("FILE RECEIVED")
                    .font(.system(size: 10.5, weight: .bold))
                    .tracking(1.3)
                Spacer()
                if let device { PhoneTag(name: device, color: .white, onDark: true) }
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 18, height: 18)
                        .background(.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
            .foregroundStyle(.white.opacity(0.9))

            HStack(spacing: 6) {
                Text(name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(FileFormat.bytes(size))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
                    .fixedSize()
            }

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                Text("Saved to Downloads/Bounce")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                Button("Show in Finder", action: onShow)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.white.opacity(0.14), in: Capsule())
                Button("Open", action: onOpen)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(red: 0.08, green: 0.11, blue: 0.17))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.white, in: Capsule())
            }
        }
        .padding(16)
        .frame(width: 380, height: Self.height, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.14, green: 0.19, blue: 0.28),
                                              Color(red: 0.05, green: 0.08, blue: 0.13)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .shadow(color: .black.opacity(0.4), radius: 20, y: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.12))
        )
        .padding(12)
    }
}
