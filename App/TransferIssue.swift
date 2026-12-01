import SwiftUI

enum TransferIssue {
    case missingFiles, full, permission, fileLimit
    case destination, engine(String), paused, queued, metadata, checking, noFiles, peers, limited, waiting

    var title: String {
        switch self {
        case .missingFiles: String(localized: "Downloaded files are missing")
        case .full: String(localized: "Download disk is full")
        case .permission: String(localized: "Cannot write to the download folder")
        case .fileLimit: String(localized: "Too many files open")
        case .destination: String(localized: "Download folder unavailable")
        case .engine(let message): message
        case .paused: String(localized: "Paused")
        case .queued: String(localized: "Waiting in queue")
        case .metadata: String(localized: "Waiting for the file list")
        case .checking: String(localized: "Checking local files")
        case .noFiles: String(localized: "No files selected")
        case .peers: String(localized: "No connected peers")
        case .limited: String(localized: "Global download limit reached")
        case .waiting: String(localized: "Connected, waiting for data")
        }
    }

    var nextStep: String? {
        switch self {
        case .missingFiles: String(localized: "Locate the files, or retry to download the missing pieces.")
        case .full: String(localized: "Free up space on the download disk, then retry.")
        case .permission: String(localized: "Check folder permissions or choose a writable location.")
        case .fileLimit: String(localized: "Choose the Halo profile in Speed settings and retry.")
        case .destination: String(localized: "Reconnect the disk or locate the files on another volume.")
        case .engine: String(localized: "Check that the download folder is writable and has enough space, then retry.")
        case .paused, .checking: nil
        case .queued: String(localized: "Move this transfer to the front so it gets the next available slot.")
        case .metadata: String(localized: "A peer must provide the file list before the download can start.")
        case .noFiles: String(localized: "Select at least one file below.")
        case .peers: String(localized: "Try refreshing peers. A transfer can only start when a peer is available.")
        case .limited: String(localized: "Raise the download limit in Settings or wait for bandwidth to free up.")
        case .waiting: String(localized: "Peers are connected but have not sent data yet.")
        }
    }
}

struct TransferIssueView: View {
    @Environment(Store.self) private var store
    @Environment(\.openSettings) private var openSettings
    let transfer: Transfer
    let issue: TransferIssue
    let locate: () -> Void
    @State private var refreshed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(issue.title, systemImage: "info.circle").font(.callout.weight(.semibold))
            if let step = issue.nextStep {
                Text(step).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch issue {
            case .destination, .missingFiles, .permission:
                HStack {
                    if !transfer.files.isEmpty { Button("Locate Files…", action: locate) }
                    Button("Retry") { store.engine.resume(transfer.id) }
                }
            case .fileLimit:
                Button("Open Speed Settings") { openSettings(.general) }
                Button("Retry") { store.engine.resume(transfer.id) }
            case .engine, .full:
                Button("Retry") { store.engine.resume(transfer.id) }
            case .paused:
                Button("Resume") { store.togglePause(transfer) }
            case .queued:
                Button("Move to Front") { store.engine.moveToFront(transfer.id) }
            case .metadata, .peers:
                Button(refreshed ? "Refresh Requested" : "Refresh Peers") {
                    store.engine.refreshPeers(transfer.id)
                    refreshed = true
                }
                .disabled(refreshed)
                .task(id: refreshed) {
                    guard refreshed else { return }
                    try? await Task.sleep(for: .seconds(12))
                    if !Task.isCancelled { refreshed = false }
                }
            case .limited:
                Button("Open Speed Settings") { openSettings(.general) }
            case .checking, .noFiles, .waiting:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }
}
