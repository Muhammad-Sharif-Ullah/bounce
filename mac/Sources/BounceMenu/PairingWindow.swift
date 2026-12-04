import AppKit
import Combine
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import BounceCore

/// Floating window that pairs a phone: a QR code while pairing is open, then the 6-digit code to
/// confirm when a phone pairs by code. Closing it ends the pairing session.
final class PairingWindowController {
    private var panel: NSPanel?
    private weak var model: BounceModel?
    private var pairingWatch: AnyCancellable?

    func show(model: BounceModel) {
        self.model = model
        if model.pairing == nil { model.openPairing() }
        // No identity: `openPairing` left the reason in `model.lastError`.
        guard model.pairing != nil else { return }

        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.contentView = NSHostingView(rootView: PairingView(model: model, onClose: { [weak self] in
            self?.close()
        }))
        position(panel)
        panel.orderFrontRegardless()

        // The session ends on expiry, when a phone pairs or on stop: the window goes with it.
        pairingWatch = model.$pairing
            .receive(on: DispatchQueue.main)
            .sink { [weak self] session in
                if session == nil { self?.hide() }
            }
    }

    /// The user closed the window: end the session too.
    func close() {
        hide()
        model?.closePairing()
    }

    private func hide() {
        pairingWatch = nil
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let size = NSSize(width: PairingView.size.width + 24, height: PairingView.size.height + 24)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return panel
    }

    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.screens.first
            ?? NSScreen.main
        guard let screen else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(
            x: visible.maxX - size.width - 24,
            y: visible.maxY - size.height - 12
        ))
    }
}

// MARK: - QR code

enum QRCode {
    /// The QR code for `text` at one pixel per module (correction level M). Draw it with
    /// `.interpolation(.none)` so the modules stay sharp when scaled.
    static func image(for text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}

// MARK: - Views

/// Binds the pairing card to the model.
struct PairingView: View {
    static let size = CGSize(width: 340, height: 384)

    @ObservedObject var model: BounceModel
    let onClose: () -> Void

    var body: some View {
        PairingCard(
            macName: model.macName,
            url: model.pairingURL,
            expiresAt: model.pairing?.expiresAt ?? Date(),
            pending: model.pendingCode.map { PendingPairing(peerID: $0.peerID, code: $0.code, name: $0.name) },
            onPair: { peerID, code in model.confirmCode(peerID: peerID, code: code) },
            onCancel: { peerID in model.rejectCode(peerID: peerID) },
            onClose: onClose
        )
    }
}

/// The phone waiting for the Mac to confirm its code, as rendered.
struct PendingPairing: Equatable {
    let peerID: UUID
    let code: String
    let name: String
}

struct PairingCard: View {
    let macName: String
    let url: String?
    let expiresAt: Date
    let pending: PendingPairing?
    let onPair: (UUID, String) -> Void
    let onCancel: (UUID) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let pending {
                CodeConfirmation(pending: pending, onPair: onPair, onCancel: onCancel)
            } else {
                qrBody
            }
        }
        .padding(18)
        .frame(width: PairingView.size.width, height: PairingView.size.height, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.14, green: 0.19, blue: 0.28),
                            Color(red: 0.05, green: 0.08, blue: 0.13)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .shadow(color: .black.opacity(0.4), radius: 20, y: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.12))
        )
        .padding(12)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 18))
            Text("PAIR A PHONE")
                .font(.system(size: 10.5, weight: .bold))
                .tracking(1.4)
            Spacer()
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(Self.countdown(until: expiresAt, now: context.date))
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.14), in: Capsule())
                    .help("Pairing closes when this reaches 0:00")
            }
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 22, height: 22)
                    .background(.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Stop pairing")
        }
        .foregroundStyle(.white.opacity(0.92))
    }

    private var qrBody: some View {
        VStack(spacing: 12) {
            Group {
                if let url, let qr = QRCode.image(for: url) {
                    Image(decorative: qr, scale: 1)
                        .interpolation(.none)
                        .resizable()
                        .aspectRatio(1, contentMode: .fit)
                } else {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 204, height: 204)
            .padding(12)
            .background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(spacing: 4) {
                Text("Scan with Bounce on your phone")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Text("Or on the phone tap **Pair with code**")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.75))
                Text("This Mac appears as “\(macName)”")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.top, 2)
            }
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }

    static func countdown(until end: Date, now: Date) -> String {
        let left = max(0, Int(end.timeIntervalSince(now).rounded(.up)))
        return String(format: "%d:%02d", left / 60, left % 60)
    }
}

/// The code a phone shows, for the user to compare. The buttons send back the peer and code this
/// view was built with, never whatever is pending at click time, so a swap between render and
/// click cannot approve another phone.
private struct CodeConfirmation: View {
    let pending: PendingPairing
    let onPair: (UUID, String) -> Void
    let onCancel: (UUID) -> Void

    var body: some View {
        let peerID = pending.peerID
        let code = pending.code
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            Image(systemName: "iphone.radiowaves.left.and.right")
                .font(.system(size: 30))
                .foregroundStyle(.white.opacity(0.85))
            VStack(spacing: 4) {
                Text(pending.name)
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text("wants to pair with this Mac")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.7))
            }
            Text(code)
                .font(.system(size: 46, weight: .bold, design: .monospaced))
                .tracking(6)
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
            Text("Pair only if the phone shows the same code.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { onCancel(peerID) }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(.white.opacity(0.14), in: Capsule())
                Button("Pair") { onPair(peerID, code) }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color(red: 0.08, green: 0.11, blue: 0.17))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 7)
                    .background(.white, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
