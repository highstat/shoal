import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AddSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var magnet = ""
    @State private var importing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add a torrent").font(.title2.weight(.bold))
            Text("Paste a magnet link or choose a .torrent file. Shoal checks what’s inside before it downloads anything.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("magnet:?xt=urn:btih:…", text: $magnet, axis: .vertical)
                .lineLimit(2...4)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
            HStack(spacing: 10) {
                Button("Choose .torrent File…") { importing = true }
                    .shoalButton()
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Choose Files…") { store.add(magnet: magnet) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!magnet.lowercased().hasPrefix("magnet:"))
                    .shoalButton(prominent: true)
            }
        }
        .padding(24)
        .frame(width: 540)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.torrent], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                urls.forEach(store.add(file:))
            } else if case .failure(let error) = result, (error as NSError).code != NSUserCancelledError {
                store.alert = error.localizedDescription
            }
        }
    }


}

struct SettingsView: View {
    @Environment(Store.self) private var store
    @AppStorage("downloadLimitKB") private var downloadKB = 0
    @AppStorage("uploadLimitKB") private var uploadKB = 0
    @AppStorage("listenPort") private var port = 51413
    @AppStorage("playbackPlayer") private var playbackPlayer = "system"
    @AppStorage("playbackApplication") private var playbackApplication = ""
    @State private var handlerMessage: String?

    var body: some View {
        @Bindable var notifications = DownloadNotifications.shared
        Form {
            Section("Downloads") {
                LabeledContent("Save to") {
                    HStack {
                        Text(store.downloadFolder.path).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                        Button("Change…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            if panel.runModal() == .OK, let url = panel.url { store.downloadFolder = url }
                        }
                    }
                }
            }
            Section("Notifications") {
                Toggle("Notify when a download finishes", isOn: $notifications.enabled)
                if notifications.enabled && notifications.denied {
                    Text("Allow Shoal in System Settings → Notifications.").font(.callout)
                }
                if let error = notifications.deliveryError { Text(error).font(.callout) }
            }
            Section("Playback") {
                Picker("Video player", selection: $playbackPlayer) {
                    Text("System default").tag("system")
                    Text("Shoal").tag("shoal")
                    if !playbackApplication.isEmpty {
                        Text(URL(fileURLWithPath: playbackApplication).deletingPathExtension().lastPathComponent).tag("custom")
                    }
                }
                Button("Choose Another Player…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.applicationBundle]
                    panel.directoryURL = URL(fileURLWithPath: "/Applications")
                    if panel.runModal() == .OK, let app = panel.url {
                        playbackApplication = app.path
                        playbackPlayer = "custom"
                    }
                }
            }
            Section("Speed") {
                TextField("Download limit, KB/s (0 = none)", value: $downloadKB, format: .number)
                TextField("Upload limit, KB/s (0 = none)", value: $uploadKB, format: .number)
                    .onSubmit { store.applyLimits(downloadKB: downloadKB, uploadKB: uploadKB) }
                Button("Apply Limits") { store.applyLimits(downloadKB: downloadKB, uploadKB: uploadKB) }
            }
            Section("Network") {
                TextField("Listening port", value: $port, format: .number.grouping(.never))
                Text("Takes effect the next time Shoal starts.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Default app") {
                Button("Open Magnet Links and .torrent Files with Shoal") { makeDefault() }
                if let handlerMessage { Text(handlerMessage).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .task { await notifications.refreshSettings() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await notifications.refreshSettings() }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .padding(.vertical, 8)
    }

    private func makeDefault() {
        let app = Bundle.main.bundleURL
        Task {
            do {
                try await NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "magnet")
                try await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: .torrent)
                handlerMessage = String(localized: "Done. Magnet links and .torrent files now open in Shoal.")
            } catch {
                handlerMessage = error.localizedDescription
            }
        }
    }
}

struct MenuBarLabel: View {
    @Environment(Store.self) private var store
    var body: some View {
        let t = store.totals
        if t.onTheMove > 0, let ready = t.readyBy {
            Label("\(t.onTheMove) · \(Format.clock(ready))", systemImage: "arrow.down.circle")
        } else {
            Image(systemName: t.onTheMove > 0 ? "arrow.down.circle" : "arrow.down.circle.dotted")
        }
    }
}

struct MenuBarView: View {
    @Environment(Store.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let t = store.totals
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                if t.onTheMove > 0 {
                    if let ready = t.readyBy { Text("All ready by \(Format.clock(ready))").font(.headline) }
                    else { Text("Downloading").font(.headline) }
                    if t.blocked > 0 { Text("\(t.onTheMove) on the move · \(t.blocked) blocked").foregroundStyle(.secondary) }
                    else { Text("\(t.onTheMove) on the move").foregroundStyle(.secondary) }
                } else {
                    Text("Nothing downloading").font(.headline)
                    Text("\(store.transfers.count) transfers").foregroundStyle(.secondary)
                }
            }
            if t.onTheMove > 0 {
                Divider()
                ForEach(store.transfers.filter(\.isOnTheMove).prefix(6)) { x in
                    HStack(spacing: 8) {
                        Image(systemName: (x.kind ?? .other).symbol).foregroundStyle(.secondary).frame(width: 16)
                        Text(x.snap.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(x.snap.eta.map(Format.duration) ?? "—").foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            Divider()
            Button(store.allPaused ? "Resume Everything" : "Pause Everything") {
                store.allPaused ? store.resumeAll() : store.pauseAll()
            }
            Button("Add Torrent…") { show(); store.showAdd = true }
            Button("Open Shoal") { show() }
            Divider()
            Button("Quit Shoal") { NSApp.terminate(nil) }
        }
        .buttonStyle(.plain)
        .padding(14)
        .frame(width: 300)
    }

    private func show() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
