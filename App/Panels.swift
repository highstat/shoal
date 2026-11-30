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
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            PrivacySettings().tabItem { Label("Privacy", systemImage: "lock.shield") }
            RulesSettings().tabItem { Label("Rules", systemImage: "laptopcomputer") }
            SortingSettings().tabItem { Label("Sorting", systemImage: "folder") }
        }
        .frame(width: 540)
    }
}

private struct GeneralSettings: View {
    @Environment(Store.self) private var store
    @AppStorage("downloadLimitKB") private var downloadKB = 0
    @AppStorage("uploadLimitKB") private var uploadKB = 0
    @AppStorage("listenPort") private var port = 51413
    @AppStorage("playbackPlayer") private var playbackPlayer = "shoal"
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
            Section {
                Picker("Video player", selection: $playbackPlayer) {
                    Text("Shoal (plays MKV, AVI and more)").tag("shoal")
                    Text("System default").tag("system")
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
            } header: {
                Text("Playback")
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

private struct PrivacySettings: View {
    @AppStorage("vpnOnly") private var vpnOnly = false
    @AppStorage("requireEncryption") private var requireEncryption = false
    @AppStorage("blocklistURL") private var blocklistURL = ""

    var body: some View {
        let rules = Rules.shared
        let conditions = Conditions.shared
        Form {
            Section {
                Toggle("Download only through a VPN", isOn: $vpnOnly)
                    .onChange(of: vpnOnly) { rules.evaluate() }
                LabeledContent("VPN") {
                    if let vpn = conditions.vpnInterface {
                        Label(String(localized: "Connected (\(vpn))"), systemImage: "checkmark.shield")
                    } else {
                        Label("Not connected", systemImage: "xmark.shield").foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("Shoal sends all traffic through the VPN and pauses the moment it disconnects, so your address never shows outside it. Router port mapping and local peer discovery are off while this is on.")
            }
            Section {
                Toggle("Require encrypted connections", isOn: Binding(get: { requireEncryption }, set: { rules.setEncryption(required: $0) }))
            } footer: {
                Text("Hides BitTorrent traffic from networks that slow it down. You may connect to fewer people.")
            }
            Section {
                TextField("Blocklist address (P2P or eMule DAT, may be .gz)", text: $blocklistURL)
                HStack {
                    Button(rules.updatingBlocklist ? "Updating…" : "Update") {
                        if let url = URL(string: blocklistURL.trimmingCharacters(in: .whitespaces)) {
                            Task { await rules.updateBlocklist(from: url) }
                        }
                    }
                    .disabled(rules.updatingBlocklist || blocklistURL.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Choose File…") {
                        let panel = NSOpenPanel()
                        if panel.runModal() == .OK, let url = panel.url { Task { await rules.updateBlocklist(from: url) } }
                    }
                    .disabled(rules.updatingBlocklist)
                    Spacer()
                    if rules.blocklistRanges != nil {
                        Button("Remove", role: .destructive) { Task { await rules.clearBlocklist() } }
                    }
                }
                if let ranges = rules.blocklistRanges {
                    Text("\(ranges) address ranges blocked").font(.callout).foregroundStyle(.secondary)
                }
                if let status = rules.blocklistStatus {
                    Text(status).font(.callout).foregroundStyle(.red)
                }
            } header: {
                Text("IP blocklist")
            } footer: {
                Text("Peers from listed address ranges are never connected.")
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 8)
    }
}

private struct RulesSettings: View {
    @AppStorage("pauseOnBattery") private var pauseOnBattery = false
    @AppStorage("pauseOnExpensive") private var pauseOnExpensive = false
    @AppStorage("slowDuringCalls") private var slowDuringCalls = false

    var body: some View {
        let rules = Rules.shared
        let conditions = Conditions.shared
        Form {
            Section {
                Toggle("Pause on battery power", isOn: $pauseOnBattery)
                Toggle("Pause on a phone hotspot or in Low Data Mode", isOn: $pauseOnExpensive)
                Toggle("Slow down during calls", isOn: $slowDuringCalls)
            } footer: {
                Text("A call is detected when an app is using the microphone. Downloads drop to 2 MB/s and sharing to 64 KB/s until it ends.")
            }
            Section("Right now") {
                LabeledContent("Power", value: conditions.onBattery ? String(localized: "Battery") : String(localized: "Power adapter"))
                LabeledContent("Network", value: conditions.expensiveNetwork ? String(localized: "Metered") : String(localized: "Regular"))
                LabeledContent("Microphone", value: conditions.microphoneInUse ? String(localized: "In use") : String(localized: "Not in use"))
            }
        }
        .onChange(of: pauseOnBattery) { rules.evaluate() }
        .onChange(of: pauseOnExpensive) { rules.evaluate() }
        .onChange(of: slowDuringCalls) { rules.evaluate() }
        .formStyle(.grouped)
        .padding(.vertical, 8)
    }
}

private struct SortingSettings: View {
    @AppStorage("sortFinished") private var sortFinished = false
    @State private var revision = 0

    var body: some View {
        Form {
            Section {
                Toggle("Sort finished downloads", isOn: $sortFinished)
            } footer: {
                Text("Moves what finishes in your download folder: films, series into a folder per show and season, music, and apps. Shoal keeps sharing from the new place. Downloads saved to a folder you picked stay where they are.")
            }
            Section("Folders") {
                ForEach(SortTarget.allCases) { target in
                    LabeledContent {
                        HStack {
                            Text(target.folder.path).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                            Button("Change…") {
                                let panel = NSOpenPanel()
                                panel.canChooseDirectories = true
                                panel.canChooseFiles = false
                                panel.canCreateDirectories = true
                                if panel.runModal() == .OK, let url = panel.url {
                                    UserDefaults.standard.set(url.path, forKey: target.defaultsKey)
                                    revision += 1
                                }
                            }
                        }
                    } label: {
                        Text(target.title)
                    }
                }
                .id(revision)
            }
            .disabled(!sortFinished)
        }
        .formStyle(.grouped)
        .padding(.vertical, 8)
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
