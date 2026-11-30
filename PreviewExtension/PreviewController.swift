import AppKit
import QuickLookUI
import SwiftUI

@MainActor
final class PreviewController: NSViewController, @preconcurrency QLPreviewingController {
    private var request: Task<Void, Never>?

    override func loadView() {
        view = NSView()
        preferredContentSize = NSSize(width: 620, height: 520)
    }

    func preparePreviewOfFile(at url: URL, completionHandler: @escaping (Error?) -> Void) {
        request?.cancel()
        request = Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try TorrentMetadata(file: url) }
            }.value
            guard !Task.isCancelled else { completionHandler(CancellationError()); return }
            let preview = NSHostingView(rootView: TorrentQuickLook(result: result))
            preview.translatesAutoresizingMaskIntoConstraints = false
            view.subviews.forEach { $0.removeFromSuperview() }
            view.addSubview(preview)
            NSLayoutConstraint.activate([
                preview.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                preview.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                preview.topAnchor.constraint(equalTo: view.topAnchor),
                preview.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
            completionHandler(nil)
        }
    }
}

private struct TorrentQuickLook: View {
    let result: Result<TorrentMetadata, Error>

    var body: some View {
        switch result {
        case .success(let torrent):
            VStack(alignment: .leading, spacing: 14) {
                Text(torrent.name).font(.title2.bold()).lineLimit(2).textSelection(.enabled)
                Text("\(torrent.files.count) files · \(size(torrent.size))").foregroundStyle(.secondary)
                if let finding = torrent.finding {
                    Label(finding, systemImage: "exclamationmark.shield")
                        .foregroundStyle(.orange)
                }
                Divider()
                List {
                    OutlineGroup(ManifestNode.tree(torrent.files.prefix(5_000).enumerated().map { ($0.offset, $0.element.path, $0.element.size) }), children: \.children) { node in
                        HStack {
                            Label(node.name, systemImage: node.children == nil ? "doc" : "folder")
                            Spacer()
                            if let length = node.size {
                                Text(size(length)).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                }
                if torrent.files.count > 5_000 {
                    Text("Showing the first 5,000 files.").font(.caption).foregroundStyle(.secondary)
                }
                Text("Preview based on the file list. File contents have not been checked.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(22)
        case .failure(let error):
            ContentUnavailableView("Torrent preview unavailable", systemImage: "doc.badge.ellipsis",
                                   description: Text(error.localizedDescription))
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
