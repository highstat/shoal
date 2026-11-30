// App state. Lives on the main actor; the engine pushes snapshots here about once a second.
// Each transfer is its own @Observable object, so an update repaints only that row.

import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// What a torrent mostly contains. Drawn as a numbered metro line.
enum Kind: Int, CaseIterable, Identifiable {
    case films = 1, series, apps, music, other
    var id: Int { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .films: "Films"
        case .series: "Series"
        case .apps: "Apps and systems"
        case .music: "Music"
        case .other: "Other"
        }
    }
    var color: Color {
        switch self {
        case .films: Color(red: 0.84, green: 0.15, blue: 0.18)
        case .series: Color(red: 0.17, green: 0.53, blue: 0.27)
        case .apps: Color(red: 0.04, green: 0.44, blue: 0.76)
        case .music: Color(red: 0.54, green: 0.35, blue: 0.21)
        case .other: Color(red: 0.49, green: 0.23, blue: 0.56)
        }
    }

    static func classify(name: String, files: [FileSnapshot]) -> Kind {
        let video: Set<String> = ["mkv", "mp4", "avi", "mov", "m4v", "wmv", "webm", "ts", "m2ts", "mpg", "mpeg"]
        let audio: Set<String> = ["mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "alac", "ape"]
        let apps: Set<String> = ["iso", "dmg", "pkg", "img", "app", "exe", "msi", "deb", "rpm", "appimage", "ipa", "apk"]
        var bytes: [Kind: Int64] = [:]
        for f in files {
            let ext = (f.path as NSString).pathExtension.lowercased()
            if video.contains(ext) { bytes[.films, default: 0] += f.size }
            else if audio.contains(ext) { bytes[.music, default: 0] += f.size }
            else if apps.contains(ext) { bytes[.apps, default: 0] += f.size }
            else { bytes[.other, default: 0] += f.size }
        }
        guard let top = bytes.max(by: { $0.value < $1.value })?.key else { return .other }
        if top == .films, name.range(of: #"(?i)\bS\d{1,2}(E\d{1,3})?\b|season|сезон"#, options: .regularExpression) != nil {
            return .series
        }
        return top
    }
}

enum SidebarItem: Hashable {
    case all, downloading, sharing, finished
    case kind(Kind)
}

@MainActor @Observable
final class Transfer: Identifiable {
    let id: String
    var snap: TransferSnapshot
    var kind: Kind?
    var files: [FileSnapshot] = []

    init(_ snap: TransferSnapshot) {
        id = snap.id
        self.snap = snap
    }

    var isOnTheMove: Bool { !snap.isDone && snap.trust != .blocked && !snap.paused }
}

struct Totals: Equatable {
    var onTheMove = 0
    var blocked = 0
    var readyBy: Date?
    var downloadRate = 0
    var uploadRate = 0
}

@MainActor @Observable
final class Store {
    static let shared = Store()

    private(set) var transfers: [Transfer] = []
    private(set) var totals = Totals()
    var selection: Transfer.ID?
    /// A just-added transfer to select once it shows up in the list (the list drops selections it can't show yet).
    @ObservationIgnored private var pendingSelection: Transfer.ID?
    var sidebar: SidebarItem = .all
    var search = ""
    var showAdd = false
    var pendingMagnet = ""
    var alert: String?
    var downloadFolder: URL {
        didSet { UserDefaults.standard.set(downloadFolder.path, forKey: "downloadFolder") }
    }

    @ObservationIgnored private var index: [String: Transfer] = [:]
    @ObservationIgnored let engine: Engine

    static var stateDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Shoal", isDirectory: true)
    }

    private init() {
        let defaults = UserDefaults.standard
        let saved = defaults.string(forKey: "downloadFolder")
        downloadFolder = saved.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let port = defaults.integer(forKey: "listenPort")
        engine = Engine(stateDirectory: Self.stateDirectory, port: port > 0 ? port : 51413)
        engine.setRateLimits(download: defaults.integer(forKey: "downloadLimitKB") * 1024,
                             upload: defaults.integer(forKey: "uploadLimitKB") * 1024)
        engine.start { snaps in
            Task { @MainActor in Store.shared.apply(snaps) }
        }
    }

    // MARK: snapshots

    func apply(_ snaps: [TransferSnapshot]) {
        var seen = Set<String>()
        var order: [Transfer] = []
        for s in snaps {
            seen.insert(s.id)
            if let t = index[s.id] {
                if t.snap != s { t.snap = s }
                order.append(t)
            } else {
                let t = Transfer(s)
                index[s.id] = t
                order.append(t)
            }
        }
        let removed = index.keys.filter { !seen.contains($0) }
        for id in removed { index[id] = nil }
        order.sort { a, b in
            if a.snap.isDone != b.snap.isDone { return !a.snap.isDone }
            return a.snap.addedTime > b.snap.addedTime
        }
        if order.map(\.id) != transfers.map(\.id) { transfers = order }
        // Only drop the selection when that transfer was removed; a just-added one may not be listed yet.
        if let sel = selection, removed.contains(sel) { selection = nil }
        if let p = pendingSelection, index[p] != nil {
            pendingSelection = nil
            Task { @MainActor in self.selection = p }
        }

        var t = Totals()
        var latest: TimeInterval = 0
        for x in order {
            t.downloadRate += x.snap.downloadRate
            t.uploadRate += x.snap.uploadRate
            if x.snap.trust == .blocked { t.blocked += 1 }
            if x.isOnTheMove {
                t.onTheMove += 1
                if let eta = x.snap.eta { latest = max(latest, eta) }
            }
        }
        if t.onTheMove > 0, latest > 0 { t.readyBy = Date().addingTimeInterval(latest).roundedToMinute }
        if t != totals { totals = t }

        // Learn what each torrent holds once its file list arrives.
        for x in order where x.kind == nil && x.snap.hasMetadata {
            let id = x.id
            Task {
                let files = await engine.files(of: id)
                guard !files.isEmpty, let t = index[id] else { return }
                t.kind = Kind.classify(name: t.snap.name, files: files)
                t.files = files
            }
        }
    }

    func refreshFiles(of id: String) async {
        let files = await engine.files(of: id)
        if let t = index[id], t.files != files { t.files = files }
    }

    func transfer(_ id: String?) -> Transfer? { id.flatMap { index[$0] } }

    var visible: [Transfer] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return transfers.filter { t in
            let pass: Bool
            switch sidebar {
            case .all: pass = true
            case .downloading: pass = !t.snap.isDone && t.snap.trust != .blocked
            case .sharing: pass = t.snap.state == .seeding && t.snap.trust != .blocked
            case .finished: pass = t.snap.isDone
            case .kind(let k): pass = t.kind == k
            }
            return pass && (q.isEmpty || t.snap.name.lowercased().contains(q))
        }
    }

    func count(_ item: SidebarItem) -> Int {
        transfers.reduce(0) { n, t in
            switch item {
            case .all: n + 1
            case .downloading: n + (t.snap.isDone || t.snap.trust == .blocked ? 0 : 1)
            case .sharing: n + (t.snap.state == .seeding && t.snap.trust != .blocked ? 1 : 0)
            case .finished: n + (t.snap.isDone ? 1 : 0)
            case .kind(let k): n + (t.kind == k ? 1 : 0)
            }
        }
    }

    // MARK: adding

    /// Handles magnet links and .torrent files from anywhere: Finder, the browser, drag and drop.
    func open(_ url: URL) {
        if url.scheme?.lowercased() == "magnet" { add(magnet: url.absoluteString) }
        else if url.isFileURL, url.pathExtension.lowercased() == "torrent" { add(file: url) }
        NSApp.activate(ignoringOtherApps: true)
    }

    func add(magnet: String) {
        let link = magnet.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = downloadFolder
        Task {
            do { pendingSelection = try await engine.addMagnet(link, saveTo: folder) }
            catch { alert = error.localizedDescription }
        }
    }

    func add(file: URL) {
        let folder = downloadFolder
        let access = file.startAccessingSecurityScopedResource()
        Task {
            defer { if access { file.stopAccessingSecurityScopedResource() } }
            do { pendingSelection = try await engine.addTorrentFile(file, saveTo: folder) }
            catch { alert = error.localizedDescription }
        }
    }

    // MARK: actions

    func togglePause(_ t: Transfer) { t.snap.paused ? engine.resume(t.id) : engine.pause(t.id) }
    func remove(_ t: Transfer, deleteFiles: Bool) { engine.remove(t.id, deleteFiles: deleteFiles) }
    func setWanted(_ t: Transfer, file: FileSnapshot, _ wanted: Bool) {
        engine.setFilePriority(t.id, file: file.id, priority: wanted ? 4 : 0)
        if let i = t.files.firstIndex(where: { $0.id == file.id }) { t.files[i].priority = wanted ? 4 : 0 }
    }
    func setSequential(_ t: Transfer, _ on: Bool) { engine.setSequential(t.id, on) }
    func downloadAnyway(_ t: Transfer) { engine.overrideTrust(t.id) }

    var allPaused: Bool { !transfers.isEmpty && transfers.allSatisfy { $0.snap.paused || $0.snap.isDone } }
    func pauseAll() { for t in transfers where !t.snap.paused { engine.pause(t.id) } }
    func resumeAll() { for t in transfers where t.snap.paused && t.snap.trust != .blocked { engine.resume(t.id) } }

    func reveal(_ t: Transfer) {
        let url = URL(fileURLWithPath: t.snap.savePath).appendingPathComponent(t.snap.name)
        if FileManager.default.fileExists(atPath: url.path) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        else { NSWorkspace.shared.open(URL(fileURLWithPath: t.snap.savePath)) }
    }

    /// Opens the biggest wanted file with its default app (for watching while it downloads).
    func openMain(_ t: Transfer) {
        guard let f = t.files.filter(\.wanted).max(by: { $0.size < $1.size }) else { return reveal(t) }
        NSWorkspace.shared.open(URL(fileURLWithPath: t.snap.savePath).appendingPathComponent(f.path))
    }

    func applyLimits(downloadKB: Int, uploadKB: Int) {
        UserDefaults.standard.set(downloadKB, forKey: "downloadLimitKB")
        UserDefaults.standard.set(uploadKB, forKey: "uploadLimitKB")
        engine.setRateLimits(download: downloadKB * 1024, upload: uploadKB * 1024)
    }

    func shutdown() { engine.shutdown(timeout: 5) }
}

extension Date {
    var roundedToMinute: Date {
        Date(timeIntervalSinceReferenceDate: (timeIntervalSinceReferenceDate / 60).rounded(.up) * 60)
    }
}

extension UTType {
    static let torrent = UTType(importedAs: "org.bittorrent.torrent", conformingTo: .data)
}
