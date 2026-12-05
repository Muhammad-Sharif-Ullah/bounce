import AppKit
import SwiftUI
import UniformTypeIdentifiers
import BounceCore

private enum FilesTheme {
    static let green = Color(red: 0.29, green: 0.85, blue: 0.51)
    static let red = Color(red: 0.94, green: 0.27, blue: 0.33)
    static let blue = Color(red: 0.42, green: 0.68, blue: 1.0)
}

enum FileFormat {
    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    /// Bytes per second since `startedAt`, or nil before there is anything to measure.
    static func speed(_ t: FileTransfer, now: Date = Date()) -> Double? {
        guard let start = t.startedAt, t.transferred > 0 else { return nil }
        let elapsed = now.timeIntervalSince(start)
        return elapsed > 0.2 ? Double(t.transferred) / elapsed : nil
    }

    static func timeLeft(_ seconds: Double) -> String {
        if seconds < 60 { return "\(max(1, Int(seconds.rounded()))) s left" }
        if seconds < 3600 { return "\(Int((seconds / 60).rounded())) min left" }
        return String(format: "%.1f h left", seconds / 3600)
    }
}

/// The Files tab: send files to a phone (drop zone, Choose files…, phone picker) and the list of
/// transfers in both directions. Received files are never opened automatically.
struct FilesView: View {
    let transfers: [FileTransfer]
    /// Connected phones, the possible targets.
    let phones: [Phone]
    /// The phone to send to unless the user picks another: the selected filter, else the newest.
    let defaultPhoneID: String?
    /// Colour tags when several phones are known.
    let tag: (String) -> PhoneTag?
    /// Short feedback, e.g. "Skipped 1 folder (send files, not folders)".
    var status: String? = nil
    let onSend: ([URL], String) -> Void
    let onCancel: (String) -> Void
    let onClear: () -> Void

    @State private var picked: String?
    @State private var dropTargeted = false

    private var targetID: String? {
        if let picked, phones.contains(where: { $0.id == picked }) { return picked }
        if let defaultPhoneID, phones.contains(where: { $0.id == defaultPhoneID }) { return defaultPhoneID }
        return phones.max { $0.connectedAt < $1.connectedAt }?.id
    }

    private var target: Phone? { phones.first { $0.id == targetID } }

    var body: some View {
        VStack(spacing: 0) {
            dropZone
                .padding(.horizontal, 14)
                .padding(.top, 10)
            if let status {
                Text(status)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 5)
            }
            HStack(spacing: 6) {
                Text("Transfers")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("\(transfers.count)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                Spacer()
                if transfers.contains(where: { $0.state.isFinished }) {
                    Button("Clear", action: onClear)
                        .buttonStyle(.borderless)
                        .font(.system(size: 10))
                        .help("Remove finished transfers from the list")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 4)
            if transfers.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.up.arrow.down.circle")
                        .font(.system(size: 24))
                        .foregroundStyle(.tertiary)
                    Text("No transfers yet")
                        .font(.system(size: 12, weight: .medium))
                    Text("Files shared from the phone are saved to Downloads/Bounce.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 30)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(transfers) { t in
                            FileTransferRow(transfer: t, tag: tag(t.phoneID), onCancel: { onCancel(t.id) })
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }
        }
    }

    // MARK: Drop zone

    private var dropZone: some View {
        let active = target != nil
        return VStack(spacing: 7) {
            Image(systemName: "arrow.up.doc")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(dropTargeted ? FilesTheme.blue : .secondary)
            Text(active ? "Drop files to send to \(target?.name ?? "the phone")" : "Connect a phone to send files")
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 8) {
                Button("Choose files…", action: choose)
                    .controlSize(.small)
                    .disabled(!active)
                if phones.count > 1 {
                    Picker("To", selection: Binding(get: { targetID ?? "" }, set: { picked = $0 })) {
                        ForEach(phones) { p in Text(p.name).tag(p.id) }
                    }
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Phone to send to")
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(dropTargeted ? FilesTheme.blue.opacity(0.10) : Color.secondary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(dropTargeted ? FilesTheme.blue : Color.secondary.opacity(0.35),
                              style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
        )
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            guard let id = targetID else { return false }
            Self.loadURLs(providers) { urls in if !urls.isEmpty { onSend(urls, id) } }
            return true
        }
    }

    private func choose() {
        guard let id = targetID else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Send"
        panel.message = "Choose files to send to \(target?.name ?? "the phone")"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        onSend(panel.urls, id)
    }

    /// File URLs from a drop, delivered on the main queue.
    static func loadURLs(_ providers: [NSItemProvider], _ done: @escaping ([URL]) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL { lock.lock(); urls.append(url); lock.unlock() }
                group.leave()
            }
        }
        group.notify(queue: .main) { done(urls) }
    }
}

// MARK: - Row

struct FileTransferRow: View {
    let transfer: FileTransfer
    var tag: PhoneTag?
    let onCancel: () -> Void
    /// Fixed clock for previews and renders; nil = now.
    var now: Date?

    private var toMac: Bool { transfer.direction == .toMac }
    private var tint: Color {
        switch transfer.state {
        case .failed: return FilesTheme.red
        case .cancelled: return .secondary
        default: return toMac ? FilesTheme.blue : FilesTheme.green
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: toMac ? "arrow.down" : "arrow.up")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(tint.opacity(0.14), in: Circle())
                .help(toMac ? "From the phone" : "To the phone")
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(transfer.name)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let tag { tag }
                }
                detail
            }
            Spacer(minLength: 4)
            trailing
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(0.05))
        )
    }

    @ViewBuilder
    private var detail: some View {
        let size = FileFormat.bytes(transfer.size)
        switch transfer.state {
        case .queued:
            caption("Waiting for the phone · \(size)")
        case .active:
            ProgressView(value: transfer.fraction)
                .progressViewStyle(.linear)
                .tint(tint)
                .controlSize(.small)
            caption(activeText)
        case .done:
            caption(toMac ? "Saved to Downloads/Bounce · \(size)" : "Sent · \(size)")
        case .failed(let message):
            Text("Failed · \(message)")
                .font(.system(size: 10))
                .foregroundStyle(FilesTheme.red)
                .lineLimit(2)
        case .cancelled:
            caption("Cancelled")
        }
    }

    private var activeText: String {
        var parts = ["\(FileFormat.bytes(transfer.transferred)) of \(FileFormat.bytes(transfer.size))"]
        if let speed = FileFormat.speed(transfer, now: now ?? Date()), speed > 0 {
            parts.append("\(FileFormat.bytes(Int64(speed)))/s")
            parts.append(FileFormat.timeLeft(Double(transfer.size - transfer.transferred) / speed))
        }
        return parts.joined(separator: " · ")
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    @ViewBuilder
    private var trailing: some View {
        switch transfer.state {
        case .queued, .active:
            RemoveButton(help: "Cancel transfer", action: onCancel)
        case .done(let url?):
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            .buttonStyle(.borderless)
            .font(.system(size: 10.5))
        default:
            EmptyView()
        }
    }
}
