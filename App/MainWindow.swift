import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class MetricPreferences {
    static let shared = MetricPreferences()
    var exact = UserDefaults.standard.bool(forKey: "exactMetrics") {
        didSet { UserDefaults.standard.set(exact, forKey: "exactMetrics") }
    }
}

enum Format {
    static func bytes(_ n: Int64) -> String {
        if MetricPreferences.shared.exact {
            return String(localized: "\(n.formatted()) bytes")
        }
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: n)
    }
    static func rate(_ n: Int) -> String { bytes(Int64(n)) + "/s" }
    static func duration(_ t: TimeInterval) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.allowedUnits = t >= 3600 ? [.hour, .minute] : (t < 60 ? [.second] : [.minute])
        f.maximumUnitCount = 2
        return f.string(from: max(1, t)) ?? ""
    }
    static func clock(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }
}

struct ContentView: View {
    @Environment(Store.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
        } detail: {
            TransferListView()
                .frame(minWidth: 340)
                .safeAreaInset(edge: .top, spacing: 0) { RuleBanner() }
        }
        .inspector(isPresented: $store.showDetails) {
            InspectorView()
                .inspectorColumnWidth(min: 300, ideal: 340, max: 440)
        }
        .navigationTitle("Shoal")
        .navigationSubtitle(subtitle)
        .searchable(text: $store.search, placement: .toolbar, prompt: Text("Search transfers"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    store.allPaused ? store.resumeAll() : store.pauseAll()
                } label: {
                    Label {
                        Text(store.allPaused ? "Resume All" : "Pause All")
                    } icon: {
                        Image(systemName: store.allPaused ? "play" : "pause")
                            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    }
                    .shoalAnimation(value: store.allPaused)
                }
                .help(store.allPaused ? "Resume all transfers" : "Pause all transfers")
                .disabled(store.transfers.isEmpty)
            }
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .primaryAction) { addButton }
                    .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .primaryAction) { addButton }
            }
            ToolbarItem(placement: .automatic) {
                Button { store.showDetails.toggle() } label: {
                    Label("Details", systemImage: "sidebar.right")
                        .labelStyle(.titleAndIcon)
                }
                .accessibilityIdentifier("transfer-details")
                .accessibilityValue(store.showDetails ? Text("Shown") : Text("Hidden"))
                .disabled(store.selection == nil && !store.showDetails)
                .help("Show or hide details")
            }
        }
        .shoalAnimation(ShoalMotion.panel, value: store.showDetails)
        .onAppear { store.reopenMain = { openWindow(id: "main") } }
        .sheet(isPresented: $store.showAdd) {
            ZStack {
                if let source = store.drafts.first {
                    ReviewSheet(source: source, folder: store.downloadFolder)
                        .id(source.id)
                        .transition(.opacity)
                } else {
                    AddSheet().transition(.opacity)
                }
            }
            .shoalAnimation(ShoalMotion.panel, value: store.drafts.first?.id)
        }
        .sheet(isPresented: $store.showTransmissionImport) { TransmissionImportSheet() }
        .sheet(item: Binding(get: { store.virusTotalFile.map(IdentifiedURL.init) }, set: { store.virusTotalFile = $0?.url })) {
            VTCheckSheet(file: $0.url)
        }
        .sheet(isPresented: Binding(get: { Feeds.shared.showWindow }, set: { Feeds.shared.showWindow = $0 })) { FeedsView() }
        .sheet(isPresented: Binding(get: { AppUpdates.shared.showWindow }, set: { AppUpdates.shared.showWindow = $0 })) { AppUpdatesView() }
        .alert("Shoal", isPresented: Binding(get: { store.alert != nil }, set: { if !$0 { store.alert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.alert ?? "")
        }
        .dropDestination(for: URL.self) { urls, _ in
            let usable = urls.filter { $0.scheme == "magnet" || $0.pathExtension.lowercased() == "torrent" }
            usable.forEach(store.open)
            return !usable.isEmpty
        }
        .onPasteCommand(of: [.plainText, .url]) { _ in
            if let s = NSPasteboard.general.string(forType: .string), s.lowercased().hasPrefix("magnet:") { store.add(magnet: s) }
        }
    }

    private var addButton: some View {
        AddTransferControl()
    }

    private var subtitle: Text {
        let t = store.totals
        if t.onTheMove == 0 { return Text("\(store.transfers.count) transfers") }
        if let ready = t.readyBy { return Text("\(t.onTheMove) on the move · all ready by \(Format.clock(ready))") }
        return Text("\(t.onTheMove) on the move")
    }
}

struct SidebarView: View {
    @Environment(Store.self) private var store
    @AppStorage(AppUpdates.enabledKey) private var appUpdates = false
    @FocusState private var focused: Bool

    private var items: [SidebarItem] {
        [.all, .downloading, .sharing, .finished] + Kind.allCases.filter { store.count(.kind($0)) > 0 }.map { .kind($0) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                NavRow(item: .all, title: "All Transfers", symbol: "tray.full")
                NavRow(item: .downloading, title: "Downloading", symbol: "arrow.down")
                NavRow(item: .sharing, title: "Sharing", symbol: "arrow.up")
                NavRow(item: .finished, title: "Finished", symbol: "checkmark.circle")
                let kinds = Kind.allCases.filter { store.count(.kind($0)) > 0 }
                if !kinds.isEmpty {
                    Text("Categories")
                        .font(.caption.weight(.semibold)).foregroundStyle(ShoalPalette.muted)
                        .padding(.horizontal, 10).padding(.top, 14).padding(.bottom, 4)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(kinds) { k in NavRow(item: .kind(k), title: k.title, symbol: k.symbol) }
                }
                FeedsButton().padding(.top, 14)
                if appUpdates { UpdatesButton() }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            guard let i = items.firstIndex(of: store.sidebar) else { return }
            switch direction {
            case .up where i > 0: store.sidebar = items[i - 1]
            case .down where i < items.count - 1: store.sidebar = items[i + 1]
            default: break
            }
        }
        .safeAreaInset(edge: .bottom) { DiskFooter().padding(12) }
        .accessibilityLabel(Text("Sidebar"))
    }
}

/// Opens the Feeds window; shows how many feeds are active.
private struct FeedsButton: View {
    @State private var hover = false
    var body: some View {
        let feeds = Feeds.shared.feeds
        Button { Feeds.shared.showWindow = true } label: {
            HStack(spacing: 9) {
                Image(systemName: "dot.radiowaves.up.forward").font(.system(size: 13)).foregroundStyle(ShoalPalette.muted).frame(width: 18)
                Text("Feeds").foregroundStyle(ShoalPalette.ink)
                Spacer(minLength: 6)
                if !feeds.isEmpty { Counter(value: feeds.filter(\.enabled).count) }
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hover ? ShoalPalette.ink.opacity(0.05) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("RSS feeds that download new episodes automatically")
    }
}

/// Opens App Updates; shows how many apps have an update.
private struct UpdatesButton: View {
    @State private var hover = false
    var body: some View {
        let count = AppUpdates.shared.available.count
        Button { AppUpdates.shared.showWindow = true } label: {
            HStack(spacing: 9) {
                Image(systemName: "arrow.down.app").font(.system(size: 13)).foregroundStyle(ShoalPalette.muted).frame(width: 18)
                Text("App Updates").foregroundStyle(ShoalPalette.ink)
                Spacer(minLength: 6)
                if count > 0 { Counter(value: count) }
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hover ? ShoalPalette.ink.opacity(0.05) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Newer versions of your apps from their developers, the App Store and Homebrew")
        .accessibilityValue(count > 0 ? Text("\(count) updates") : Text(""))
    }
}

/// Explains a paused or slowed session and offers the way out.
private struct RuleBanner: View {
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let rules = Rules.shared
        Group {
            if let hold = rules.active {
                bar(symbol: symbol(hold), text: message(hold)) {
                    if hold == .vpnMissing {
                        Button("Privacy Settings…") { openSettings(.privacy) }
                    } else {
                        Button("Resume Anyway") { rules.resumeAnyway() }
                    }
                }
            } else if rules.throttled {
                bar(symbol: "phone", text: String(localized: "Slowed down while the microphone is in use.")) { EmptyView() }
            } else if rules.scheduled, let end = rules.scheduleEnds {
                bar(symbol: "clock", text: String(localized: "Scheduled speed limits until \(Format.clock(end)).")) { EmptyView() }
            }
        }
        .animation(reduceMotion ? nil : ShoalMotion.panel, value: rules.active)
        .animation(reduceMotion ? nil : ShoalMotion.panel, value: rules.throttled)
        .animation(reduceMotion ? nil : ShoalMotion.panel, value: rules.scheduled)
    }

    private func bar<Actions: View>(symbol: String, text: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(ShoalPalette.ink).frame(width: 18)
            Text(text).font(.callout).foregroundStyle(ShoalPalette.ink).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            actions().buttonStyle(ShoalButtonStyle()).controlSize(.small)
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
        .background(ShoalPalette.subtle)
        .overlay(alignment: .bottom) { Rectangle().fill(ShoalPalette.border).frame(height: 1) }
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityElement(children: .contain)
    }

    private func symbol(_ hold: Rules.Hold) -> String {
        switch hold {
        case .vpnMissing: "lock.shield"
        case .battery: "battery.50"
        case .expensive: "personalhotspot"
        }
    }

    private func message(_ hold: Rules.Hold) -> String {
        switch hold {
        case .vpnMissing: String(localized: "Paused: the VPN is off. Shoal only downloads through a VPN.")
        case .battery: String(localized: "Paused while on battery power.")
        case .expensive: String(localized: "Paused on a phone hotspot or in Low Data Mode.")
        }
    }
}

/// A side-navigation item: selected items get a subtle fill and an ink marker on the leading edge.
private struct NavRow: View {
    @Environment(Store.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover = false
    let item: SidebarItem
    let title: LocalizedStringKey
    let symbol: String

    var body: some View {
        let selected = store.sidebar == item
        Button { store.sidebar = item } label: {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(selected ? ShoalPalette.ink : ShoalPalette.muted)
                    .frame(width: 18)
                Text(title)
                    .foregroundStyle(ShoalPalette.ink)
                    .fontWeight(selected ? .semibold : .regular)
                Spacer(minLength: 6)
                Counter(value: store.count(item))
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? ShoalPalette.ink.opacity(0.09) : (hover ? ShoalPalette.ink.opacity(0.05) : .clear))
            }
            .overlay(alignment: .leading) {
                if selected {
                    Capsule().fill(ShoalPalette.ink).frame(width: 3, height: 18).offset(x: -6)
                        .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(reduceMotion ? nil : ShoalMotion.fade, value: selected)
        .animation(reduceMotion ? nil : ShoalMotion.fade, value: hover)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// A Primer-style counter pill.
struct Counter: View {
    let value: Int
    var body: some View {
        Text("\(value)")
            .font(.caption.weight(.medium)).monospacedDigit()
            .foregroundStyle(ShoalPalette.ink)
            .padding(.horizontal, 7).padding(.vertical, 1)
            .background(Capsule().fill(ShoalPalette.ink.opacity(0.08)))
            .contentTransition(.numericText())
    }
}

private struct DiskFooter: View {
    @Environment(Store.self) private var store
    @State private var capacity: Capacity?

    private struct Capacity: Equatable {
        let free: Int64
        let total: Int64
    }

    var body: some View {
        ZStack {
            if let capacity {
                VStack(alignment: .leading, spacing: 6) {
                    Label("\(Format.bytes(capacity.free)) free", systemImage: "internaldrive")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        .contentTransition(.numericText())
                    ProgressView(value: 1 - Double(capacity.free) / Double(capacity.total))
                        .progressViewStyle(DotRailStyle(moving: false))
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .shoalBox()
            }
        }
        .shoalAnimation(value: capacity)
        .task(id: store.downloadFolder) {
            let folder = store.downloadFolder
            while !Task.isCancelled {
                let reading = await Task.detached { () -> (free: Int64, total: Int64)? in
                    let values = try? URL(fileURLWithPath: folder.path).resourceValues(forKeys: [
                        .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey
                    ])
                    guard let free = values?.volumeAvailableCapacityForImportantUsage,
                          let total = values?.volumeTotalCapacity, total > 0 else { return nil }
                    return (min(max(0, free), Int64(total)), Int64(total))
                }.value
                guard !Task.isCancelled else { return }
                capacity = reading.map { Capacity(free: $0.free, total: $0.total) }
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }
}

struct TransferListView: View {
    @Environment(Store.self) private var store

    var body: some View {
        let items = store.visible
        let moving = items.filter(\.isOnTheMove)
        let paused = items.filter { $0.snap.paused && !$0.snap.isDone && $0.snap.trust != .blocked }
        let blocked = items.filter { $0.snap.trust == .blocked }
        let done = items.filter { $0.snap.isDone }
        let order = moving + blocked + paused + done
        Group {
            if store.transfers.isEmpty {
                EmptyState()
            } else if items.isEmpty {
                ContentUnavailableView.search
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                        group("On the move · \(moving.count)", moving)
                        group("Stopped at the contents check · \(blocked.count)", blocked)
                        group("Paused", paused)
                        group("Finished · \(done.count)", done)
                    }
                    .padding(.bottom, 12)
                }
                .focusable()
                .focusEffectDisabled()
                .onMoveCommand { direction in
                    let ids = order.map(\.id)
                    guard !ids.isEmpty else { return }
                    let i = store.selection.flatMap(ids.firstIndex(of:))
                    switch direction {
                    case .up: store.selection = ids[max(0, (i ?? ids.count) - 1)]
                    case .down: store.selection = ids[min(ids.count - 1, (i ?? -1) + 1)]
                    default: break
                    }
                }
                .onKeyPress(.escape) {
                    guard store.selection != nil else { return .ignored }
                    store.selection = nil
                    return .handled
                }
            }
        }
    }

    @ViewBuilder
    private func group(_ title: LocalizedStringKey, _ transfers: [Transfer]) -> some View {
        if !transfers.isEmpty {
            Section {
                ForEach(transfers) { t in
                    SelectableRow(transfer: t)
                    if t.id != transfers.last?.id { Divider().padding(.leading, 66) }
                }
            } header: {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ShoalPalette.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(ShoalPalette.subtle)
                    .overlay(alignment: .top) { Rectangle().fill(ShoalPalette.border).frame(height: 1) }
                    .overlay(alignment: .bottom) { Rectangle().fill(ShoalPalette.border).frame(height: 1) }
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }
}

/// A queue row that draws its own neutral selection instead of the system accent highlight.
private struct SelectableRow: View {
    @Environment(Store.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover = false
    let transfer: Transfer

    var body: some View {
        let selected = store.selection == transfer.id
        TransferRow(transfer: transfer)
            .padding(.horizontal, 16).padding(.vertical, 4)
            .background(selected ? ShoalPalette.ink.opacity(0.08) : (hover ? ShoalPalette.ink.opacity(0.035) : .clear))
            .overlay(alignment: .leading) {
                if selected { Rectangle().fill(ShoalPalette.ink).frame(width: 2).transition(.opacity) }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { store.details(transfer) }
            .onTapGesture { store.selection = transfer.id }
            .onHover { hover = $0 }
            .animation(reduceMotion ? nil : ShoalMotion.fade, value: selected)
            .animation(reduceMotion ? nil : ShoalMotion.fade, value: hover)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(selected ? [.isSelected] : [])
            .accessibilityAction { store.selection = transfer.id }
    }
}

private struct EmptyState: View {
    @Environment(Store.self) private var store
    var body: some View {
        ContentUnavailableView {
            VStack(spacing: 10) {
                MetadataOrb(active: false).frame(width: 58, height: 58)
                Text("No transfers yet")
            }
        } description: {
            Text("Drop a .torrent file here, paste a magnet link with ⌘V, or click a magnet link in your browser. Shoal looks inside every torrent before downloading anything.")
        } actions: {
            Button("Add Torrent…") { store.showAdd = true }.shoalButton(prominent: true)
        }
    }
}

struct TransferRow: View {
    @Environment(Store.self) private var store
    @Environment(\.openSettings) private var openSettings
    let transfer: Transfer
    @State private var locating = false
    @State private var refreshRequested = false
    @State private var confirmRemove = false

    var body: some View {
        let s = transfer.snap
        HStack(spacing: 12) {
            KindTile(kind: transfer.kind, tone: attention ? .red : (transfer.isOnTheMove ? ShoalPalette.ink : ShoalPalette.muted))
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(transfer.displayName).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if s.downloadRate > 0 && !s.isDone {
                        Text("↓ \(Format.rate(s.downloadRate))")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            .contentTransition(.numericText())
                            .fixedSize()
                    }
                }
                Text(summary).font(.callout).foregroundStyle(attention ? Color.red : .secondary)
                    .lineLimit(1).truncationMode(.tail)
                if !s.isDone && !attention && s.hasMetadata {
                    ProgressView(value: min(1, max(0, s.progress)))
                        .progressViewStyle(DotRailStyle(moving: !s.paused && s.downloadRate > 0))
                        .accessibilityLabel(Text("Download progress"))
                        .padding(.top, 3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
            let displayedTitle: LocalizedStringKey = action == .refresh && refreshRequested ? "Refresh Requested" : action.title
            Button { activate() } label: {
                Text(displayedTitle).lineLimit(1).contentTransition(.opacity)
                    .shoalAnimation(value: action)
                    .shoalAnimation(value: refreshRequested)
            }
            .buttonStyle(ShoalButtonStyle())
            .controlSize(.small)
            .fixedSize()
            .disabled(action == .refresh && refreshRequested)
            .help(actionHelp)
            .accessibilityIdentifier("primary-" + transfer.id)
            .accessibilityLabel(Text(displayedTitle) + Text(", ") + Text(transfer.displayName))
        }
        .padding(.vertical, 6)
        .tag(transfer.id)
        .sheet(isPresented: $locating) { ExistingFilesSheet(transfer: transfer) }
        .task(id: refreshRequested) {
            guard refreshRequested else { return }
            try? await Task.sleep(for: .seconds(12))
            if !Task.isCancelled { refreshRequested = false }
        }
        .contextMenu {
            Button("Details") { store.details(transfer) }
            if s.trust != .blocked && !s.isDone {
                Button(s.paused ? "Resume" : "Pause") { store.togglePause(transfer) }
            }
            Button("Show in Finder") { store.reveal(transfer) }
            Divider()
            Button("Remove…", role: .destructive) { confirmRemove = true }
        }
        .confirmationDialog("Remove “\(transfer.displayName)”?", isPresented: $confirmRemove) {
            Button("Remove from List") { store.remove(transfer, deleteFiles: false) }
            Button("Remove and Delete Files", role: .destructive) { store.remove(transfer, deleteFiles: true) }
        } message: {
            Text("Removing from the list keeps the downloaded files.")
        }
    }

    private var attention: Bool { transfer.snap.trust == .blocked || transfer.snap.diskIssue != 0 || !transfer.snap.error.isEmpty || virusWarning != nil }
    /// A file in this transfer that several antivirus engines flag.
    private var virusWarning: (file: String, verdict: VTVerdict)? {
        let root = URL(fileURLWithPath: transfer.snap.savePath).appendingPathComponent(transfer.snap.name)
        guard let worst = VirusTotal.shared.worst(under: root), worst.verdict.level == .danger else { return nil }
        return worst
    }
    private var stalled: Bool {
        let s = transfer.snap
        return s.hasMetadata && s.state == .downloading && !s.paused && s.downloadRate == 0
    }
    private enum Action {
        case review, watch, reveal, resume, diagnostics, pause, locate, retry, front, settings, refresh

        var title: LocalizedStringKey {
            switch self {
            case .front: "Move to Front"
            case .refresh: "Refresh Peers"
            case .settings: "Open Speed Settings"
            case .locate: "Locate Files…"
            case .retry: "Retry"
            case .review: "Review"
            case .watch: "Watch"
            case .reveal: "Show in Finder"
            case .resume: "Resume"
            case .diagnostics: "Diagnostics"
            case .pause: "Pause"
            }
        }
    }
    private var action: Action {
        if transfer.snap.trust == .blocked || virusWarning != nil { return .review }
        if transfer.snap.storageMissing || transfer.snap.diskIssue == Int(SHOAL_DISK_MISSING_FILES) { return transfer.files.isEmpty ? .retry : .locate }
        if !transfer.snap.error.isEmpty { return .retry }
        if transfer.canWatch { return .watch }
        if transfer.snap.isDone { return .reveal }
        if transfer.snap.paused { return .resume }
        switch transfer.issue {
        case .queued: return .front
        case .peers, .metadata: return .refresh
        case .limited: return .settings
        case .noFiles: return .diagnostics
        default: return stalled ? .diagnostics : .pause
        }
    }
    private var actionHelp: String {
        transfer.issue?.nextStep ?? transfer.snap.name
    }

    private func activate() {
        switch action {
        case .front: store.engine.moveToFront(transfer.id)
        case .locate: locating = true
        case .retry: store.engine.resume(transfer.id)
        case .settings: openSettings()
        case .refresh:
            store.engine.refreshPeers(transfer.id)
            refreshRequested = true
        case .review: store.details(transfer)
        case .diagnostics: store.details(transfer, diagnostics: true)
        case .watch: store.watch(transfer)
        case .reveal: store.reveal(transfer)
        case .resume, .pause: store.togglePause(transfer)
        }
    }
    private var summary: String {
        let s = transfer.snap
        if s.trust == .blocked { return Trust.sentence(s) }
        if let warning = virusWarning {
            return String(localized: "VirusTotal: \(warning.verdict.malicious) antivirus engines flag “\(warning.file)”")
        }
        if let reason = transfer.stallReason { return reason }
        if let eta = transfer.playbackETA { return String(localized: "Estimated playback buffer: \(Format.duration(eta))") }
        if s.isDone {
            let base = String(localized: "Finished") + " · " + Format.bytes(s.totalWanted)
            return transfer.sortedTo.map { base + " · " + String(localized: "moved to \($0.lastPathComponent)") } ?? base
        }
        let size = String(localized: "\(Format.bytes(s.totalWantedDone)) of \(Format.bytes(s.totalWanted))")
        if let eta = s.eta { return size + " · " + String(localized: "\(Format.duration(eta)) left") }
        return size
    }

}

enum Trust {
    static func sentence(_ s: TransferSnapshot) -> String {
        sentence(s.reason, detail: s.trustDetail)
    }

    static func sentence(_ reason: TrustReason, detail: String) -> String {
        let file = (detail as NSString).lastPathComponent
        switch reason {
        case .disguisedProgram: return String(localized: "Holds “\(file)”, a program in a torrent that looks like a video. Nothing was downloaded.")
        case .noVideo: return String(localized: "Named like a video, but there is no video inside. Nothing was downloaded.")
        case .archivedVideo: return String(localized: "The video is packed in an archive (“\(file)”). This is a common trick; check it before opening.")
        case .shortcut: return String(localized: "Holds a Windows shortcut (“\(file)”) that could run a program. Nothing was downloaded.")
        case .none: return ""
        }
    }
}

struct IdentifiedURL: Identifiable {
    let url: URL
    var id: String { url.path }
}
