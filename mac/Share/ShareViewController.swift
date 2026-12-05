import AppKit

/// Share-menu extension: collects the shared file URLs and hands their paths to the Bounce app
/// through its `bounce-mac://send` URL. Bounce itself asks the user to confirm before sending,
/// so nothing here can send a file on its own. No UI: the sheet closes immediately.
@objc(ShareViewController)
final class ShareViewController: NSViewController {
    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
            .filter { $0.hasItemConformingToTypeIdentifier("public.file-url") }

        let group = DispatchGroup()
        let lock = NSLock()
        var paths: [String] = []
        for provider in providers {
            group.enter()
            provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                defer { group.leave() }
                let url: URL? = (item as? URL)
                    ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                guard let url, url.isFileURL else { return }
                lock.lock(); paths.append(url.path); lock.unlock()
            }
        }
        group.notify(queue: .main) { [weak self] in
            self?.handOff(paths)
        }
    }

    private func handOff(_ paths: [String]) {
        if !paths.isEmpty {
            var components = URLComponents()
            components.scheme = "bounce-mac"
            components.host = "send"
            components.queryItems = paths.map { URLQueryItem(name: "p", value: $0) }
            if let url = components.url {
                NSWorkspace.shared.open(url)
            }
        }
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
