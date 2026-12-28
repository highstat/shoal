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
            Text("Paste one magnet link per line or choose .torrent files. Review each file list before downloading.")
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
                    .disabled(Store.magnets(magnet).isEmpty)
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

enum SettingsTab: String {
    case general, privacy, rules, sorting, virusTotal
}

extension OpenSettingsAction {
    /// Opens Settings on a given tab, or switches the open window to it.
    func callAsFunction(_ tab: SettingsTab) {
        UserDefaults.standard.set(tab.rawValue, forKey: "settingsTab")
        callAsFunction()
    }
}

struct SettingsView: View {
    @AppStorage("settingsTab") private var tab = SettingsTab.general.rawValue

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag(SettingsTab.general.rawValue)
            PrivacySettings().tabItem { Label("Privacy", systemImage: "lock.shield") }.tag(SettingsTab.privacy.rawValue)
            VirusTotalSettings().tabItem { Label("VirusTotal", systemImage: "checkmark.shield") }.tag(SettingsTab.virusTotal.rawValue)
            RulesSettings().tabItem { Label("Rules", systemImage: "laptopcomputer") }.tag(SettingsTab.rules.rawValue)
            SortingSettings().tabItem { Label("Sorting", systemImage: "folder") }.tag(SettingsTab.sorting.rawValue)
        }
        .frame(width: 540)
    }
}

private struct GeneralSettings: View {
    @Environment(Store.self) private var store
    @AppStorage("downloadLimitKB") private var downloadKB = 0
    @AppStorage("uploadLimitKB") private var uploadKB = 0
    @AppStorage("performanceProfile") private var profile = 1
    @AppStorage("listenPort") private var port = 51413
    @AppStorage("playbackPlayer") private var playbackPlayer = "shoal"
    @AppStorage("playbackApplication") private var playbackApplication = ""
    @AppStorage(AppUpdates.enabledKey) private var appUpdates = false
    @State private var handlerMessage: String?

    var body: some View {
        @Bindable var metrics = MetricPreferences.shared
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
            CompletionScriptSettings()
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
                Picker("Performance profile", selection: $profile) {
                    Text("Halo").tag(0)
                    Text("Orbit").tag(1)
                    Text("Nova").tag(2)
                }
                .onChange(of: profile) { store.engine.setProfile(profile) }
                Toggle("Show exact byte counts and rates", isOn: $metrics.exact)
                TextField("Download limit, KB/s (0 = none)", value: $downloadKB, format: .number)
                TextField("Upload limit, KB/s (0 = none)", value: $uploadKB, format: .number)
                    .onSubmit { store.applyLimits(downloadKB: downloadKB, uploadKB: uploadKB) }
                Button("Apply Limits") { store.applyLimits(downloadKB: downloadKB, uploadKB: uploadKB) }
            }
            Section("Network") {
                LabeledContent("Router port mapping") {
                    switch store.mappedPort {
                    case -2: Text("Disabled")
                    case -1: Text("Not available from this router")
                    case 0: Text("Waiting for router")
                    default: Text("Mapped port \(store.mappedPort.formatted(.number.grouping(.never)))")
                    }
                }
                LabeledContent("Engine") {
                    Text("libtorrent \(Engine.libtorrentVersion) · \(store.engine.tcpFirst ? "TCP first, uTP fallback" : "uTP first")")
                }
                TextField("Listening port", value: $port, format: .number.grouping(.never))
                Text("Takes effect the next time Shoal starts.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Default app") {
                Button("Open Magnet Links and .torrent Files with Shoal") { makeDefault() }
                if let handlerMessage { Text(handlerMessage).font(.caption).foregroundStyle(.secondary) }
            }
            Section("Beta") {
                Toggle("Show App Updates", isOn: $appUpdates)
                Text("Finds newer versions of the apps in Applications from their developers, the App Store and Homebrew. Still in testing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .onChange(of: appUpdates) { _, on in
                if !on { AppUpdates.shared.showWindow = false }
                AppUpdates.shared.start()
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
                Text("Shoal binds BitTorrent connections to a detected tunnel and pauses transfers when it disappears. Port mapping and local peer discovery are off. This setting does not cover feeds, update checks or VirusTotal requests.")
            }
            Section {
                Toggle("Require encrypted connections", isOn: Binding(get: { requireEncryption }, set: { rules.setEncryption(required: $0) }))
            } footer: {
                Text("Requires BitTorrent protocol encryption for peer connections. Peers can still see your IP address.")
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

private struct CompletionScriptSettings: View {
    @AppStorage("scriptEnabled") private var enabled = false
    @AppStorage("scriptPath") private var path = ""

    var body: some View {
        let script = CompletionScript.shared
        Section {
            Toggle("Run a script when a download finishes", isOn: $enabled)
            LabeledContent("Script") {
                HStack {
                    Text(path.isEmpty ? String(localized: "None") : (path as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = false
                        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
                        if panel.runModal() == .OK, let url = panel.url { path = url.path; enabled = true }
                    }
                }
            }
            HStack {
                Button(script.running > 0 ? "Running…" : "Run Test") { script.test() }
                    .disabled(path.isEmpty || script.running > 0)
                Button("Show Log") {
                    let log = CompletionScript.logFile
                    if FileManager.default.fileExists(atPath: log.path) { NSWorkspace.shared.open(log) }
                    else { NSWorkspace.shared.open(log.deletingLastPathComponent().deletingLastPathComponent()) }
                }
                Spacer()
                if let result = script.lastResult {
                    Text(String(localized: "Last run: \(result)")).font(.callout).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("When a download finishes")
        } footer: {
            Text("Arguments: full path, name, folder, info hash. Also in the environment: SHOAL_PATH, SHOAL_NAME, SHOAL_FOLDER, SHOAL_HASH, SHOAL_SIZE (bytes), SHOAL_KIND (films, series, apps, music, other). Runs after smart sorting, with the new path. Stopped after 10 minutes.")
        }
    }
}

/// Your own VirusTotal key: pasted here, checked with one lookup, kept in the Keychain.
private struct VirusTotalSettings: View {
    @AppStorage("virusTotalAuto") private var auto = true
    @State private var key = ""
    @State private var editing = false
    @FocusState private var keyFocused: Bool

    private var trimmed: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let vt = VirusTotal.shared
        Form {
            Section {
                if vt.hasKey && !editing {
                    LabeledContent("API key") {
                        HStack(spacing: 8) {
                            if let hint = vt.keyHint {
                                Text(hint).font(.body.monospaced()).foregroundStyle(.secondary)
                                    .accessibilityLabel(Text("Saved key ending in \(String(hint.suffix(4)))"))
                            }
                            Button("Change") { editing = true; key = ""; vt.resetKeyCheck(); keyFocused = true }
                            Button("Remove", role: .destructive) { Task { await vt.setKey(nil) } }
                        }
                    }
                    .disabled(vt.keyCheck == .checking)
                    if case .failed(let message) = vt.keyCheck {
                        Text(message).font(.callout).foregroundStyle(.red)
                    } else if vt.keyRejected {
                        Label("VirusTotal rejected this key. Enter a new one.", systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.red)
                    } else {
                        Label("Saved in Keychain.", systemImage: "checkmark")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    SecureField("API key", text: $key, prompt: Text("Paste your 64-character key"))
                        .focused($keyFocused)
                        .onSubmit(save)
                        .onChange(of: key) { vt.resetKeyCheck() }
                        .disabled(vt.keyCheck == .checking)
                    HStack(spacing: 8) {
                        status(vt.keyCheck)
                        Spacer(minLength: 8)
                        if editing {
                            Button("Cancel") { editing = false; key = ""; vt.resetKeyCheck() }
                                .disabled(vt.keyCheck == .checking)
                        }
                        if case .unreachable = vt.keyCheck {
                            Button("Save Without Checking") { Task { if await vt.setKey(trimmed) { finish() } } }
                        }
                        Button(vt.keyCheck == .checking ? "Checking…" : "Check and Save", action: save)
                            .buttonStyle(ShoalButtonStyle(prominent: true, busy: vt.keyCheck == .checking))
                            .disabled(trimmed.isEmpty || vt.keyCheck == .checking)
                            .keyboardShortcut(.defaultAction)
                    }
                }
            } header: {
                Text("Your API key")
            } footer: {
                if !vt.hasKey || editing {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("1. Create a free account at virustotal.com.")
                        Text("2. Open your profile menu and choose API key.")
                        Text("3. Copy the key and paste it above.")
                        Link("Open the API key page", destination: URL(string: "https://www.virustotal.com/gui/my-apikey")!)
                            .foregroundStyle(.primary).underline().padding(.top, 2)
                    }
                }
            }
            Section {
                Toggle("Check programs and archives when they finish", isOn: $auto).disabled(!vt.hasKey)
            } footer: {
                Text("Shoal sends only each file's SHA-256 fingerprint. A file is uploaded only when you choose to, because VirusTotal shares uploads with security companies. The free key allows 4 lookups a minute and 500 a day.")
            }
        }
        .formStyle(.grouped)
        .padding(.vertical, 8)
        .onAppear { if !vt.hasKey { keyFocused = true } }
    }

    @ViewBuilder
    private func status(_ check: VirusTotal.KeyCheck) -> some View {
        switch check {
        case .idle:
            if !trimmed.isEmpty && !VirusTotal.plausibleKey(trimmed) {
                Text("\(trimmed.count) of 64 characters").font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
        case .checking:
            Text("Asking VirusTotal…").font(.callout).foregroundStyle(.secondary)
        case .failed(let message), .unreachable(let message):
            Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func save() {
        let candidate = trimmed
        guard !candidate.isEmpty else { return }
        Task { if await VirusTotal.shared.verifyAndSave(candidate) { finish() } }
    }

    private func finish() {
        key = ""
        editing = false
    }
}

private struct RulesSettings: View {
    @AppStorage("pauseOnBattery") private var pauseOnBattery = false
    @AppStorage("pauseOnExpensive") private var pauseOnExpensive = false
    @AppStorage("slowDuringCalls") private var slowDuringCalls = false
    @AppStorage("scheduleEnabled") private var scheduleEnabled = false
    @AppStorage("scheduleFrom") private var scheduleFrom = 8 * 60
    @AppStorage("scheduleTo") private var scheduleTo = 23 * 60
    @AppStorage("scheduleDays") private var scheduleDays = 0b1111111
    @AppStorage("scheduleDownKB") private var scheduleDownKB = 1024
    @AppStorage("scheduleUpKB") private var scheduleUpKB = 128
    @AppStorage("goalEnabled") private var goalEnabled = false
    @AppStorage("goalRatio") private var goalRatio = 1.0
    @AppStorage("goalDays") private var goalDays = 0
    @AppStorage("goalAction") private var goalAction = "pause"

    /// Minutes after midnight as a time of day for DatePicker.
    private func minutes(_ value: Binding<Int>) -> Binding<Date> {
        Binding(get: {
            Calendar.current.date(byAdding: .minute, value: value.wrappedValue, to: Calendar.current.startOfDay(for: Date())) ?? Date()
        }, set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            value.wrappedValue = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        })
    }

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
            Section {
                Toggle("Use different limits on a schedule", isOn: $scheduleEnabled)
                if scheduleEnabled {
                    HStack {
                        DatePicker("From", selection: minutes($scheduleFrom), displayedComponents: .hourAndMinute)
                        DatePicker("to", selection: minutes($scheduleTo), displayedComponents: .hourAndMinute)
                    }
                    LabeledContent("Days") { WeekdayPicker(mask: $scheduleDays) }
                    TextField("Download limit, KB/s (0 = none)", value: $scheduleDownKB, format: .number)
                    TextField("Upload limit, KB/s (0 = none)", value: $scheduleUpKB, format: .number)
                }
            } header: {
                Text("Speed schedule")
            } footer: {
                Text("Outside these hours the limits from General apply. A window like 23:00 to 07:00 runs overnight.")
            }
            Section {
                Toggle("Stop sharing finished downloads", isOn: $goalEnabled)
                if goalEnabled {
                    Picker("When the ratio reaches", selection: $goalRatio) {
                        Text("No ratio goal").tag(0.0)
                        ForEach([0.5, 1.0, 1.5, 2.0, 3.0], id: \.self) { Text($0.formatted(.number.precision(.fractionLength(1)))).tag($0) }
                    }
                    Picker("Or after", selection: $goalDays) {
                        Text("No time goal").tag(0)
                        ForEach([1, 3, 7, 14, 30], id: \.self) { Text("\($0) days").tag($0) }
                    }
                    Picker("Then", selection: $goalAction) {
                        Text("Pause it").tag("pause")
                        Text("Remove it from the list (keep files)").tag("remove")
                    }
                }
            } header: {
                Text("Sharing goals")
            } footer: {
                Text("Ratio is what you gave back divided by the download's size. A transfer you resume after it stops keeps sharing.")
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
        .onChange(of: scheduleEnabled) { rules.evaluate() }
        .onChange(of: scheduleFrom) { rules.evaluate() }
        .onChange(of: scheduleTo) { rules.evaluate() }
        .onChange(of: scheduleDays) { rules.evaluate() }
        .onChange(of: scheduleDownKB) { rules.evaluate() }
        .onChange(of: scheduleUpKB) { rules.evaluate() }
        .formStyle(.grouped)
        .padding(.vertical, 8)
    }
}

/// Seven toggles in the locale's week order.
private struct WeekdayPicker: View {
    @Binding var mask: Int
    var body: some View {
        let calendar = Calendar.current
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let names = calendar.standaloneWeekdaySymbols
        let order = (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 }
        HStack(spacing: 4) {
            ForEach(order, id: \.self) { day in
                let on = mask & (1 << day) != 0
                Button { mask ^= 1 << day } label: {
                    Text(symbols[day]).font(.callout.weight(.medium)).frame(width: 26, height: 24)
                }
                .buttonStyle(ShoalButtonStyle(prominent: on))
                .controlSize(.small)
                .accessibilityLabel(Text(names[day]))
                .accessibilityAddTraits(on ? [.isSelected] : [])
            }
        }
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
                        Text(x.displayName).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(x.snap.eta.map(Format.duration) ?? "—").foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            Divider()
            Button(store.allPaused ? "Resume Everything" : "Pause Everything") {
                store.allPaused ? store.resumeAll() : store.pauseAll()
            }
            .disabled(!store.canToggleAll)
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
