import AppKit
import UniformTypeIdentifiers

/// Dropping files on the window or the tab strip is one of §9.5's entry
/// points, and behaves like every other: a tab per file, at the drop position.
///
/// Finder hands file URLs over as data and loading them is asynchronous, so
/// the drop is accepted immediately and the tabs appear when it lands.
@MainActor
enum FileDrop {
    static let types: [UTType] = [.fileURL]

    static func accept(
        _ providers: [NSItemProvider],
        at index: Int? = nil,
        in workspace: Workspace
    ) -> Bool {
        let files = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !files.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            for provider in files {
                guard let data = await provider.data(for: .fileURL),
                      let url = URL(dataRepresentation: data, relativeTo: nil)
                else { continue }
                urls.append(url)
            }
            guard !urls.isEmpty else { return }
            DocumentActions.open(urls, at: index, in: workspace)
        }
        return true
    }
}

/// Drag-to-reorder in the strip (§9.3). The payload is the tab's UUID as
/// plain text; a file drag is always tested for first, so a Finder drag —
/// which also offers its path as text — never reads as a tab.
@MainActor
enum TabDrop {
    static let types: [UTType] = FileDrop.types + [.plainText]

    static func accept(
        _ providers: [NSItemProvider],
        at index: Int,
        in workspace: Workspace
    ) -> Bool {
        if FileDrop.accept(providers, at: index, in: workspace) { return true }
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
        }) else { return false }
        Task {
            guard let data = await provider.data(for: .utf8PlainText),
                  let id = String(data: data, encoding: .utf8).flatMap(UUID.init(uuidString:)),
                  let source = workspace.tabs.firstIndex(where: { $0.id == id })
            else { return }
            workspace.move(from: source, to: index)
        }
        return true
    }
}

private extension NSItemProvider {
    @MainActor
    func data(for type: UTType) async -> Data? {
        await withCheckedContinuation { continuation in
            _ = loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }
}
