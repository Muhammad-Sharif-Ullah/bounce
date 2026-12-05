import AppKit
import Combine
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import BounceCore

/// Floating window that pairs a phone: a QR code while pairing is open, then the 6-digit code to
/// confirm when a phone pairs by code. Closing it ends the pairing session. When the session ends
/// by itself (paired, failed, timed out) the window shows why for `resultSeconds`, then hides.
final class PairingWindowController {
    /// How long the result ("Paired with …", a failure, "Pairing timed out") stays up.
    static let resultSeconds: TimeInterval = 2.5

    private var panel: NSPanel?
    private weak var model: BounceModel?
    private var pairingWatch: AnyCancellable?
    /// The pending hide after a result; cancelled when the window is shown again or hidden.
    private var hideWork: DispatchWorkItem?

    func show(model: BounceModel) {
        self.model = model
        hideWork?.cancel()
        hideWork = nil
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

        // The session ends on expiry, when a phone pairs, on a failure or on stop: the window goes
        // with it, after showing the reason if the model published one. Delivery is async, so
        // check the model again: a new session may have opened meanwhile. The watch is dropped on
        // the first end, so each session closes the window exactly once.
        pairingWatch = model.$pairing
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let model = self.model, model.pairing == nil else { return }
                self.pairingWatch = nil
                if model.pairingEnded != nil {
                    self.hideAfterResult()
                } else {
                    self.hide()
                }
            }
    }

    /// The user closed the window: end the session too (unless it already ended and the window
    /// is only showing the result).
    func close() {
        let open = model?.pairing != nil
        hide()
        if open { model?.closePairing() }
    }

    /// The view shows the result (it reads `pairingEnded` while `pairing` is nil); hide it later
    /// unless a new session was opened in the meantime.
    private func hideAfterResult() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.model?.pairing == nil else { return }
            self.hide()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.resultSeconds, execute: work)
    }

    private func hide() {
        hideWork?.cancel()
        hideWork = nil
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
        panel.hasShadow = false  // the card draws its own shadow; a window shadow traces the clear area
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
    /// Quiet zone around the symbol, in modules (the QR spec asks for 4).
    static let quietZone = 4

    /// The QR code for `text` (correction level M), black on white with a 4-module quiet zone,
    /// at a whole number of pixels per module so no module is smoothed or uneven. The image is
    /// at most `maxPoints` wide at `scale` pixels per point; show it at `scale` without resizing.
    static func image(for text: String, maxPoints: CGFloat, scale: CGFloat) -> CGImage? {
        guard let modules = modules(for: text) else { return nil }
        let count = modules.count
        let total = count + 2 * quietZone
        let pixelsPerModule = max(1, Int((maxPoints * scale).rounded(.down)) / total)
        let side = total * pixelsPerModule
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        context.interpolationQuality = .none
        context.setShouldAntialias(false)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.setFillColor(gray: 0, alpha: 1)
        for (row, line) in modules.enumerated() {
            for (column, dark) in line.enumerated() where dark {
                // CGContext's origin is bottom-left; row 0 is the top of the symbol.
                context.fill(CGRect(
                    x: (quietZone + column) * pixelsPerModule,
                    y: side - (quietZone + row + 1) * pixelsPerModule,
                    width: pixelsPerModule, height: pixelsPerModule
                ))
            }
        }
        return context.makeImage()
    }

    /// The symbol's modules (true = dark), top row first, without any quiet zone.
    static func modules(for text: String) -> [[Bool]]? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        // Read the generator's 1-pixel-per-module image, which carries its own white margin.
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 255, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .none
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        // Trim the margin: the finder patterns put dark modules on every edge of the symbol.
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width where pixels[y * width + x] < 128 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return (minY...maxY).map { y in (minX...maxX).map { x in pixels[y * width + x] < 128 } }
    }
}

// MARK: - Views

/// Binds the pairing card to the model.
struct PairingView: View {
    static let size = CGSize(width: 340, height: 384)

    @ObservedObject var model: BounceModel
    let onClose: () -> Void

    var body: some View {
        let url = model.pairingURL
        PairingCard(
            macName: model.macName,
            url: url,
            noAddress: model.pairing != nil && url == nil,
            expiresAt: model.pairing?.expiresAt ?? Date(),
            pending: model.pendingCode.map { PendingPairing(peerID: $0.peerID, code: $0.code, name: $0.name) },
            ended: model.pairing == nil ? model.pairingEnded : nil,
            warning: model.pairingWarning,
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
    @Environment(\.displayScale) private var displayScale

    let macName: String
    let url: String?
    /// Pairing is open but the Mac has no private IPv4 address: no QR code, code pairing only.
    var noAddress = false
    let expiresAt: Date
    let pending: PendingPairing?
    /// Set once the session ended by itself: the card shows only the result.
    var ended: PairingEnd? = nil
    var warning: String? = nil
    let onPair: (UUID, String) -> Void
    let onCancel: (UUID) -> Void
    let onClose: () -> Void

    static let noAddressText = "No network address — use Pair with code on your phone (or connect by USB and pair with code)"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let ended {
                PairingResult(end: ended)
            } else if let pending {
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
            if ended == nil {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(Self.countdown(until: expiresAt, now: context.date))
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.white.opacity(0.14), in: Capsule())
                        .help("Pairing closes when this reaches 0:00")
                }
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
                // Shown at its own size (whole pixels per module), never resized.
                if noAddress {
                    // Never a QR code with an empty host list: the phone could only refuse it.
                    VStack(spacing: 12) {
                        Image(systemName: "wifi.slash")
                            .font(.system(size: 30, weight: .medium))
                            .foregroundStyle(Color(red: 0.08, green: 0.11, blue: 0.17).opacity(0.7))
                        Text(Self.noAddressText)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Color(red: 0.08, green: 0.11, blue: 0.17))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(18)
                } else if let url, let qr = QRCode.image(for: url, maxPoints: 220, scale: displayScale) {
                    Image(decorative: qr, scale: displayScale)
                        .interpolation(.none)
                } else {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 220, height: 220)
            .padding(4)
            .background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(spacing: 4) {
                if !noAddress {
                    Text("Scan with your phone's camera")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("Or on the phone tap **Pair with code**")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.75))
                }
                if let warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(red: 1.0, green: 0.72, blue: 0.3))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.top, 2)
                } else {
                    Text("This Mac appears as “\(macName)”")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.top, 2)
                }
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

/// How the session ended, shown for a moment before the window hides.
private struct PairingResult: View {
    let end: PairingEnd

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            Image(systemName: symbol)
                .font(.system(size: 46, weight: .medium))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var text: String {
        switch end {
        case .paired(let name): return "Paired with \(name)"
        case .failed(let message): return message
        case .timedOut: return "Pairing timed out"
        }
    }

    private var symbol: String {
        switch end {
        case .paired: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .timedOut: return "clock"
        }
    }

    private var tint: Color {
        switch end {
        case .paired: return Color(red: 0.24, green: 0.86, blue: 0.52)
        case .failed: return Color(red: 1.0, green: 0.45, blue: 0.4)
        case .timedOut: return .white.opacity(0.7)
        }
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
