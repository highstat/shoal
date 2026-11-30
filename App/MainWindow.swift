import SwiftUI
import UniformTypeIdentifiers

enum Format {
    static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: n)
    }
    static func rate(_ n: Int) -> String { bytes(Int64(n)) + "/s" }
    static func duration(_ t: TimeInterval) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.allowedUnits = t >= 3600 ? [.hour, .minute] : [.minute]
        f.maximumUnitCount = 2
        return f.string(from: max(60, t)) ?? ""
    }
    static func clock(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }
}

struct ContentView: View {
    @Environment(Store.self) private var store
    @State private var showInspector = true

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
        } detail: {
            TransferListView()
        }
        .inspector(isPresented: $showInspector) {
            InspectorView()
                .inspectorColumnWidth(min: 300, ideal: 350, max: 440)
        }
        .navigationTitle("Shoal")
        .navigationSubtitle(subtitle)
        .searchable(text: $store.search, placement: .toolbar, prompt: Text("Search transfers"))
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    store.allPaused ? store.resumeAll() : store.pauseAll()
                } label: {
                    Label(store.allPaused ? "Resume All" : "Pause All", systemImage: store.allPaused ? "play" : "pause")
                }
                .help(store.allPaused ? "Resume all transfers" : "Pause all transfers")
                .disabled(store.transfers.isEmpty)
                Button { store.showAdd = true } label: { Label("Add Torrent", systemImage: "plus") }
                    .help("Add a magnet link or a .torrent file (⌘O)")
            }
            ToolbarItem(placement: .automatic) {
                Button { showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.right") }
                    .help("Show or hide details")
            }
        }
        .sheet(isPresented: $store.showAdd) { AddSheet() }
        .alert("Couldn’t add the torrent", isPresented: Binding(get: { store.alert != nil }, set: { if !$0 { store.alert = nil } })) {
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

    private var subtitle: Text {
        let t = store.totals
        if t.onTheMove == 0 { return Text("\(store.transfers.count) transfers") }
        if let ready = t.readyBy { return Text("\(t.onTheMove) on the move · all ready by \(Format.clock(ready))") }
        return Text("\(t.onTheMove) on the move")
    }
}

struct SidebarView: View {
    @Environment(Store.self) private var store

    var body: some View {
        @Bindable var store = store
        List(selection: $store.sidebar) {
            row(.all, "All Transfers", "list.bullet")
            row(.downloading, "Downloading", "arrow.down")
            row(.sharing, "Sharing", "arrow.up")
            row(.finished, "Finished", "checkmark.circle")
            Section("Lines") {
                ForEach(Kind.allCases) { k in
                    let n = store.count(.kind(k))
                    if n > 0 {
                        HStack(spacing: 8) {
                            LineBadge(kind: k)
                            Text(k.title)
                            Spacer()
                            Text("\(n)").foregroundStyle(.secondary).monospacedDigit()
                        }
                        .tag(SidebarItem.kind(k))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) { DiskFooter().padding(12) }
    }

    private func row(_ item: SidebarItem, _ title: LocalizedStringKey, _ symbol: String) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            Text("\(store.count(item))").foregroundStyle(.secondary).monospacedDigit()
        }
        .tag(item)
    }
}

private struct DiskFooter: View {
    @Environment(Store.self) private var store
    var body: some View {
        let values = try? store.downloadFolder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        if let free = values?.volumeAvailableCapacityForImportantUsage, let total = values?.volumeTotalCapacity, total > 0 {
            VStack(alignment: .leading, spacing: 5) {
                Text("\(Format.bytes(free)) free").font(.caption).foregroundStyle(.secondary)
                ProgressView(value: 1 - Double(free) / Double(total)).controlSize(.small)
            }
        }
    }
}

struct TransferListView: View {
    @Environment(Store.self) private var store

    var body: some View {
        @Bindable var store = store
        let items = store.visible
        let moving = items.filter { !$0.snap.isDone && $0.snap.trust != .blocked }
        let blocked = items.filter { $0.snap.trust == .blocked }
        let done = items.filter { $0.snap.isDone }
        Group {
            if store.transfers.isEmpty {
                EmptyState()
            } else {
                List(selection: $store.selection) {
                    if !moving.isEmpty { Section("On the move · \(moving.count)") { ForEach(moving) { TransferRow(transfer: $0) } } }
                    if !blocked.isEmpty { Section("Stopped at the contents check · \(blocked.count)") { ForEach(blocked) { TransferRow(transfer: $0) } } }
                    if !done.isEmpty { Section("Finished · \(done.count)") { ForEach(done) { TransferRow(transfer: $0) } } }
                }
                .listStyle(.inset)
            }
        }
    }
}

private struct EmptyState: View {
    @Environment(Store.self) private var store
    var body: some View {
        ContentUnavailableView {
            Label("No transfers yet", systemImage: "tram")
        } description: {
            Text("Drop a .torrent file here, paste a magnet link with ⌘V, or click a magnet link in your browser. Shoal looks inside every torrent before downloading anything.")
        } actions: {
            Button("Add Torrent…") { store.showAdd = true }.buttonStyle(.borderedProminent)
        }
    }
}

struct TransferRow: View {
    @Environment(Store.self) private var store
    let transfer: Transfer
    @State private var confirmRemove = false

    var body: some View {
        let s = transfer.snap
        let kind = transfer.kind ?? .other
        let selected = store.selection == transfer.id
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(s.trust == .blocked ? Color.red : .white)
                .frame(width: 44, height: 30)
                .background(RoundedRectangle(cornerRadius: 5).fill(s.trust == .blocked ? Color.red.opacity(0.12) : kind.color.opacity(transfer.kind == nil ? 0.35 : 1)))
            VStack(alignment: .leading, spacing: 3) {
                Text(s.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Text(meta).font(.callout).foregroundStyle(s.trust == .blocked ? Color.red : .secondary).lineLimit(1)
                RouteLine(state: RouteState(s), color: kind.color, number: kind.rawValue, emphasized: selected)
                    .padding(.top, 4)
            }
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 1) {
                Text(etaTitle).fontWeight(.bold).foregroundStyle(s.trust == .blocked ? Color.red : .primary)
                Text(etaSubtitle).font(.callout).foregroundStyle(.secondary)
            }
            .frame(minWidth: 86, alignment: .trailing)
        }
        .padding(.vertical, 6)
        .contextMenu {
            if s.trust != .blocked && !s.isDone {
                Button(s.paused ? "Resume" : "Pause") { store.togglePause(transfer) }
            }
            Button("Show in Finder") { store.reveal(transfer) }
            Divider()
            Button("Remove…", role: .destructive) { confirmRemove = true }
        }
        .confirmationDialog("Remove “\(s.name)”?", isPresented: $confirmRemove) {
            Button("Remove from List") { store.remove(transfer, deleteFiles: false) }
            Button("Remove and Delete Files", role: .destructive) { store.remove(transfer, deleteFiles: true) }
        } message: {
            Text("Removing from the list keeps the downloaded files.")
        }
    }

    private var symbol: String {
        if transfer.snap.trust == .blocked { return "exclamationmark.shield" }
        switch transfer.kind {
        case .films: return "film"
        case .series: return "tv"
        case .apps: return "opticaldiscdrive"
        case .music: return "music.note"
        case .other, nil: return "doc"
        }
    }

    private var meta: String {
        let s = transfer.snap
        if s.trust == .blocked { return Trust.sentence(s) }
        if !s.error.isEmpty { return s.error }
        if !s.hasMetadata { return String(localized: "Getting the file list from other people…") }
        if s.isDone {
            return s.state == .seeding ? String(localized: "Finished · still sharing with others") : String(localized: "Finished")
        }
        let size = "\(Format.bytes(s.totalWantedDone)) / \(Format.bytes(s.totalWanted))"
        if s.trust == .warning { return Trust.sentence(s) }
        if s.paused { return "\(size) · " + String(localized: "paused") }
        if s.peers == 0 { return "\(size) · " + String(localized: "looking for people sharing it") }
        return "\(size) · " + String(localized: "next: Ready") + (s.sequential ? " · " + String(localized: "you can play it now") : "")
    }

    private var etaTitle: String {
        let s = transfer.snap
        if s.trust == .blocked { return String(localized: "Blocked") }
        if s.isDone { return String(localized: "Ready") }
        if s.paused { return String(localized: "Paused") }
        if let eta = s.eta { return Format.duration(eta) }
        return "—"
    }

    private var etaSubtitle: String {
        let s = transfer.snap
        if s.trust == .blocked { return String(localized: "see why") }
        if s.isDone { return URL(fileURLWithPath: s.savePath).lastPathComponent }
        if s.paused { return "" }
        return s.eta == nil ? String(localized: "waiting") : String(localized: "to Ready")
    }
}

enum Trust {
    static func sentence(_ s: TransferSnapshot) -> String {
        let file = (s.trustDetail as NSString).lastPathComponent
        switch s.reason {
        case .disguisedProgram: return String(localized: "Holds “\(file)”, a program in a torrent that looks like a video. Nothing was downloaded.")
        case .noVideo: return String(localized: "Named like a video, but there is no video inside. Nothing was downloaded.")
        case .archivedVideo: return String(localized: "The video is packed in an archive (“\(file)”). This is a common trick; check it before opening.")
        case .shortcut: return String(localized: "Holds a Windows shortcut (“\(file)”) that could run a program. Nothing was downloaded.")
        case .none: return ""
        }
    }
}
