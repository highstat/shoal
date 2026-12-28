// App state. Lives on the main actor; the engine pushes snapshots here about once a second.
// Each transfer is its own @Observable object, so an update repaints only that row.

import AppKit
import AVFoundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// What a torrent mostly contains.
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
    var symbol: String {
        switch self {
        case .films: "film"
        case .series: "tv"
        case .apps: "shippingbox"
        case .music: "music.note"
        case .other: "doc"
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
    case all, downloading, sharing, finished, paused, attention
    case kind(Kind)
}

@MainActor @Observable
final class Transfer: Identifiable {
    let id: String
    var alias: String
    var displayName: String { alias.isEmpty ? snap.name : alias }

    func rename(_ value: String) {
        alias = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = "transferName." + id
        if alias.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(alias, forKey: key) }
    }
    var snap: TransferSnapshot
    var kind: Kind?
    var files: [FileSnapshot] = []
    var preferredVideo: FileSnapshot.ID?
    var selectedVideo: FileSnapshot.ID?
    var playable: FileSnapshot.ID?
    /// Set when smart sorting moved the finished files.
    var sortedTo: URL?
    @ObservationIgnored var refreshing = false
    @ObservationIgnored var lastFileUpdate = Date.distantPast
    @ObservationIgnored var lastProbe = Date.distantPast
    @ObservationIgnored var probedFile: Int?
    var nextChangePending = false

    var video: FileSnapshot? {
        if let next = selectedVideo ?? snap.nextFile ?? preferredVideo, let target = files.first(where: { $0.id == next && $0.isVideo && $0.wanted }) { return target }
        return files.filter { $0.wanted && $0.isVideo }.max { $0.size < $1.size }
    }
    var issue: TransferIssue? {
        if snap.trust == .blocked { return nil }
        switch snap.diskIssue {
        case Int(SHOAL_DISK_MISSING_FILES): return .missingFiles
        case Int(SHOAL_DISK_FULL): return .full
        case Int(SHOAL_DISK_PERMISSION): return .permission
        case Int(SHOAL_DISK_FILES_LIMIT): return .fileLimit
        default: break
        }
        if snap.storageMissing { return .destination }
        if !snap.error.isEmpty { return .engine(snap.error) }
        if snap.isDone { return nil }
        if snap.paused { return .paused }
        if snap.queued { return .queued }
        if !snap.hasMetadata { return .metadata }
        if snap.state == .checking { return .checking }
        if snap.totalWanted == 0 { return .noFiles }
        guard snap.downloadRate == 0 else { return nil }
        if snap.rateLimited { return .limited }
        return snap.peers == 0 ? .peers : .waiting
    }

    var stallReason: String? { issue?.title }

    var bufferStatus: String? {
        guard let video, video.id == snap.nextFile || snap.sequential,
              !snap.isDone, video.verifiedPrefix < video.playbackBuffer else { return nil }
        return String(localized: "Playback buffer: \(Format.bytes(video.verifiedPrefix)) of \(Format.bytes(video.playbackBuffer))")
    }
    var canWatch: Bool {
        snap.trust != .blocked && !snap.gated && snap.state != .checking && video != nil && video?.id == playable
    }


    init(_ snap: TransferSnapshot) {
        id = snap.id
        alias = UserDefaults.standard.string(forKey: "transferName." + snap.id) ?? ""
        self.snap = snap
    }

    var needsAttention: Bool {
        snap.trust == .blocked || snap.storageMissing || snap.diskIssue != 0 || !snap.error.isEmpty || virusWarning != nil
    }
    var virusWarning: (file: String, verdict: VTVerdict)? {
        guard !VirusTotal.shared.states.isEmpty else { return nil }
        let root = URL(fileURLWithPath: snap.savePath).appendingPathComponent(snap.name)
        guard let worst = VirusTotal.shared.worst(under: root), worst.verdict.level == .danger else { return nil }
        return worst
    }
    var isOnTheMove: Bool {
        !snap.isDone && snap.trust != .blocked && !snap.paused && snap.diskIssue == 0
            && snap.error.isEmpty && !snap.storageMissing
    }
    var isSharing: Bool { snap.isDone && !snap.paused && !snap.queued && snap.error.isEmpty }

    func matches(_ item: SidebarItem) -> Bool {
        switch item {
        case .all: true
        case .downloading: isOnTheMove
        case .sharing: isSharing
        case .finished: snap.isDone
        case .paused: snap.paused && snap.trust != .blocked
        case .attention: needsAttention
        case .kind(let k): kind == k
        }
    }
}

enum QueueSort: String, CaseIterable {
    case added, name, size, progress

    var title: LocalizedStringKey {
        switch self {
        case .added: "Newest first"
        case .name: "Name"
        case .size: "Largest first"
        case .progress: "Most complete"
        }
    }

    func ordered(_ a: Transfer, _ b: Transfer) -> Bool {
        switch self {
        case .name:
            let result = a.displayName.localizedStandardCompare(b.displayName)
            if result != .orderedSame { return result == .orderedAscending }
        case .size where a.snap.totalWanted != b.snap.totalWanted: return a.snap.totalWanted > b.snap.totalWanted
        case .progress where a.snap.progress != b.snap.progress: return a.snap.progress > b.snap.progress
        default: break
        }
        if a.snap.addedTime != b.snap.addedTime { return a.snap.addedTime > b.snap.addedTime }
        return a.id < b.id
    }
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
    var showTransmissionImport = false
    /// A file picked from the File menu for a VirusTotal check.
    var virusTotalFile: URL?
    var drafts: [ReviewSource] = []
    var showDetails = false
    var diagnosticsFor: String?
    var reopenMain: (() -> Void)?
    var alert: String?
    var downloadFolder: URL {
        didSet { UserDefaults.standard.set(downloadFolder.path, forKey: "downloadFolder") }
    }

    @ObservationIgnored private var index: [String: Transfer] = [:]
    @ObservationIgnored let engine: Engine

    private(set) var mappedPort = 0

    /// The running Shoal app that holds the session lock, if the holder is one.
    private static func lockOwner() -> NSRunningApplication? {
        let lock = stateDirectory.appendingPathComponent("session.lock")
        guard let text = try? String(contentsOf: lock, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid != getpid(),
              let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == Bundle.main.bundleIdentifier else { return nil }
        return app
    }

    static var stateDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["SHOAL_STATE_DIRECTORY"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Shoal", isDirectory: true)
    }

    private init() {
        let defaults = UserDefaults.standard
        let saved = defaults.string(forKey: "downloadFolder")
        downloadFolder = saved.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let port = defaults.integer(forKey: "listenPort")
        // Local integration runs use an isolated state directory and a loopback-only tracker.
        let environment = ProcessInfo.processInfo.environment
        let localTest = environment["SHOAL_STATE_DIRECTORY"]?.hasPrefix("/") == true && environment["SHOAL_LOOPBACK"] == "1"
        engine = Engine(stateDirectory: Self.stateDirectory, port: (1...65535).contains(port) ? port : 51413,
                        profile: defaults.object(forKey: "performanceProfile") as? Int ?? 1,
                        loopback: localTest, suspended: !localTest)
        if let message = engine.startupMessage {
            // Another Shoal window owns this data folder: bring it forward instead of opening a dead copy.
            if engine.startupError == EBUSY, let owner = Self.lockOwner() {
                owner.activate()
                DispatchQueue.main.async { NSApp.terminate(nil) }
                return
            }
            alert = message
            return
        }
        if !localTest { Rules.shared.attach(engine) }
        engine.start { snaps, completed, mappedPort in
            Task { @MainActor in
                Store.shared.mappedPort = mappedPort
                Store.shared.apply(snaps)
                for snap in completed {
                    DownloadNotifications.shared.finished(snap)
                    guard snap.trust != .blocked else { continue }
                    Task {
                        let folder = await Store.shared.sortFinished(snap)
                        CompletionScript.shared.run(for: snap, in: folder, kind: Store.shared.transfer(snap.id)?.kind)
                    }
                }
            }
        }
        if !localTest { Task { @MainActor in Feeds.shared.start(); AppUpdates.shared.start() } }
    }

    // MARK: snapshots

    func apply(_ snaps: [TransferSnapshot]) {
        var seen = Set<String>()
        var order: [Transfer] = []
        for s in snaps {
            seen.insert(s.id)
            if !s.isDone && !s.paused && s.trust != .blocked {
                DownloadNotifications.shared.prepare()
            }
            if let t = index[s.id] {
                if t.snap != s { t.snap = s }
                if let file = s.nextFile { t.preferredVideo = file }
                order.append(t)
            } else {
                let t = Transfer(s)
                index[s.id] = t
                order.append(t)
            }
        }
        let removed = index.keys.filter { !seen.contains($0) }
        for id in removed { index[id]?.rename(""); index[id] = nil }
        order.sort { a, b in
            if a.snap.isDone != b.snap.isDone { return !a.snap.isDone }
            return a.snap.addedTime > b.snap.addedTime
        }
        if order.map(\.id) != transfers.map(\.id) { transfers = order }
        applySharingGoal(order)
        // Only drop the selection when that transfer was removed; a just-added one may not be listed yet.
        if let sel = selection, removed.contains(sel) { selection = nil }
        if let p = pendingSelection, index[p] != nil {
            pendingSelection = nil
            selection = p
        }

        var t = Totals()
        var latest: TimeInterval = 0
        var missingETA = false
        for x in order {
            t.downloadRate += x.snap.downloadRate
            t.uploadRate += x.snap.uploadRate
            if x.snap.trust == .blocked { t.blocked += 1 }
            if x.isOnTheMove {
                t.onTheMove += 1
                if let eta = x.snap.eta { latest = max(latest, eta) } else { missingETA = true }
            }
        }
        if t.onTheMove > 0, !missingETA, latest > 0 { t.readyBy = Date().addingTimeInterval(latest).roundedToMinute }
        if t != totals { totals = t }

        for transfer in order where transfer.snap.hasMetadata && !transfer.refreshing {
            // A finished transfer refreshes slowly once its video is known to open; until then (for example while
            // resume data is checked after launch) keep polling so Watch appears without a 15 s wait.
            let settled = transfer.snap.isDone && transfer.kind != nil && (transfer.video == nil || transfer.playable != nil)
            let buffering = transfer.snap.nextFile != nil || transfer.snap.sequential
            let interval: TimeInterval = settled ? 15 : (buffering || transfer.snap.isDone ? 0 : 2)
            guard Date().timeIntervalSince(transfer.lastFileUpdate) >= interval else { continue }
            transfer.refreshing = true
            Task { await updateFiles(transfer) }
        }
    }

    private func updateFiles(_ t: Transfer) async {
        defer { t.refreshing = false; t.lastFileUpdate = Date() }
        let files = await engine.files(of: t.id)
        guard index[t.id] === t else { return }
        if t.files != files { t.files = files }
        if t.kind == nil && !files.isEmpty { t.kind = Kind.classify(name: t.snap.name, files: files) }
        if VirusTotal.shared.autoCheck, !t.snap.gated, t.snap.trust != .blocked, t.snap.state != .checking {
            for f in files where f.wanted && f.size > 0 && f.done == f.size && VirusTotal.isProgram(f.path) {
                if let url = fileURL(f, in: t) { VirusTotal.shared.checkIfNew(url) }
            }
        }
        guard let video = t.video, video.size > 0, !t.snap.gated, t.snap.trust != .blocked,
              t.snap.state != .checking, let url = fileURL(video, in: t) else { t.playable = nil; return }
        if video.done == video.size { t.playable = video.id; return }
        guard video.verifiedPrefix >= video.playbackBuffer else { t.playable = nil; return }
        if (UserDefaults.standard.string(forKey: "playbackPlayer") ?? "shoal") == "shoal" { t.playable = video.id; return }
        if t.probedFile == video.id && Date().timeIntervalSince(t.lastProbe) < 5 { return }
        t.probedFile = video.id
        t.lastProbe = Date()
        let asset = AVURLAsset(url: url)
        let playable = (try? await asset.load(.isPlayable)) == true
        if t.video?.id == video.id { t.playable = playable ? video.id : nil }
    }

    func transfer(_ id: String?) -> Transfer? { id.flatMap { index[$0] } }

    var visible: [Transfer] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return transfers.filter { t in
            t.matches(sidebar) && (q.isEmpty || t.displayName.localizedStandardContains(q)
                || t.snap.name.localizedStandardContains(q) || t.files.contains { $0.path.localizedStandardContains(q) })
        }
    }

    func count(_ item: SidebarItem) -> Int {
        transfers.reduce(0) { $0 + ($1.matches(item) ? 1 : 0) }
    }

    func clearFilters() {
        sidebar = .all
        search = ""
    }

    // MARK: adding

    /// Handles magnet links and .torrent files from anywhere: Finder, the browser, drag and drop.
    func open(_ url: URL) {
        if url.scheme?.lowercased() == "magnet" { add(magnet: url.absoluteString) }
        else if url.isFileURL, url.pathExtension.lowercased() == "torrent" { add(file: url) }
        reopenMain?()
        NSApp.activate(ignoringOtherApps: true)
    }

    // One link per line. Keep the original order and never silently drop malformed lines.
    static func magnets(_ text: String) -> [String] {
        var seen = Set<String>()
        var links: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let link = line.trimmingCharacters(in: .whitespaces)
            if link.isEmpty { continue }
            guard link.lowercased().hasPrefix("magnet:?"), !link.contains(where: \.isWhitespace) else { return [] }
            if seen.insert(link).inserted { links.append(link) }
        }
        return links
    }

    @discardableResult func add(magnet: String) -> Bool {
        let links = Self.magnets(magnet)
        for link in links { enqueue(.init(source: link, file: nil)) }
        return !links.isEmpty
    }

    func add(file: URL) { enqueue(.init(source: file.path, file: file)) }

    private func enqueue(_ source: ReviewSource) {
        drafts.append(source)
        showAdd = true
    }

    func cancelReviews() {
        if let token = drafts.first?.id { engine.cancelReview(token) }
        drafts.removeAll()
        showAdd = false
    }

    func finishReview(_ token: UInt64, added id: String? = nil) {
        guard drafts.first?.id == token else { return }
        engine.cancelReview(token)
        drafts.removeFirst()
        if let id {
            clearFilters()
            if index[id] != nil { selection = id }
            else { pendingSelection = id }
        }
        showAdd = !drafts.isEmpty
    }

    func showCompletedTransfer(_ id: String) {
        clearFilters()
        reopenMain?()
        NSApp.activate(ignoringOtherApps: true)
        if let item = transfer(id) { details(item) }
        else { pendingSelection = id }
    }

    func details(_ t: Transfer, diagnostics: Bool = false) {
        selection = t.id
        if diagnostics { diagnosticsFor = t.id }
        showDetails = true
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

    var canToggleAll: Bool { transfers.contains { $0.snap.trust != .blocked } }
    var allPaused: Bool { canToggleAll && transfers.allSatisfy { $0.snap.trust == .blocked || $0.snap.paused } }
    func pauseAll() { for t in transfers where !t.snap.paused && t.snap.trust != .blocked { engine.pause(t.id) } }
    func resumeAll() { for t in transfers where t.snap.paused && t.snap.trust != .blocked { engine.resume(t.id) } }

    func reveal(_ t: Transfer) {
        let url = URL(fileURLWithPath: t.snap.savePath).appendingPathComponent(t.snap.name)
        if FileManager.default.fileExists(atPath: url.path) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        else { NSWorkspace.shared.open(URL(fileURLWithPath: t.snap.savePath)) }
    }

    func fileURL(_ f: FileSnapshot, in t: Transfer) -> URL? {
        let root = URL(fileURLWithPath: t.snap.savePath).standardizedFileURL.resolvingSymlinksInPath()
        let url = root.appendingPathComponent(f.path).standardizedFileURL.resolvingSymlinksInPath()
        guard url.path.hasPrefix(root.path == "/" ? "/" : root.path + "/"), FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return url
    }

    func chooseVideo(_ file: FileSnapshot, in transfer: Transfer) {
        transfer.selectedVideo = file.id
        transfer.lastFileUpdate = .distantPast
        transfer.probedFile = nil
        if file.done < file.size {
            prioritize(transfer, file: file.id)
        }
    }

    func subtitle(for video: FileSnapshot, in transfer: Transfer) -> URL? {
        let videoPath = video.path as NSString
        let name = (videoPath.lastPathComponent as NSString).deletingPathExtension
        let parent = videoPath.deletingLastPathComponent
        let candidates = transfer.files.filter { file in
            let path = file.path as NSString
            guard file.done == file.size, file.size > 0, file.size <= 2 * 1024 * 1024,
                  path.deletingLastPathComponent == parent,
                  ["srt", "vtt"].contains(path.pathExtension.lowercased()) else { return false }
            let stem = (path.lastPathComponent as NSString).deletingPathExtension
            return stem.caseInsensitiveCompare(name) == .orderedSame
                || stem.lowercased().hasPrefix(name.lowercased() + ".")
        }
        return candidates.sorted { left, right in
            let leftName = ((left.path as NSString).lastPathComponent as NSString).deletingPathExtension
            let rightName = ((right.path as NSString).lastPathComponent as NSString).deletingPathExtension
            let exactLeft = leftName.caseInsensitiveCompare(name) == .orderedSame
            let exactRight = rightName.caseInsensitiveCompare(name) == .orderedSame
            if exactLeft != exactRight { return exactLeft }
            return leftName.localizedStandardCompare(rightName) == .orderedAscending
        }.compactMap { fileURL($0, in: transfer) }.first
    }

    func watch(_ t: Transfer) {
        guard t.canWatch, let file = t.video else {
            alert = String(localized: "The video could not be opened.")
            return
        }
        guard let url = fileURL(file, in: t) else {
            t.playable = nil
            alert = String(localized: "“\((file.path as NSString).lastPathComponent)” is no longer in the download folder. Use Locate Files… in Details to point Shoal at it.")
            return
        }

        let defaults = UserDefaults.standard
        switch defaults.string(forKey: "playbackPlayer") ?? "shoal" {
        case "shoal":
            PlayerWindows.show(PlaybackRequest(video: url, subtitle: subtitle(for: file, in: t)))
        case "custom":
            guard let path = defaults.string(forKey: "playbackApplication"), !path.isEmpty else {
                alert = String(localized: "Choose a video player in Settings.")
                return
            }
            Task {
                do {
                    _ = try await NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: path),
                                                          configuration: .init())
                } catch { alert = error.localizedDescription }
            }
        default:
            guard NSWorkspace.shared.urlForApplication(toOpen: url) != nil else {
                alert = String(localized: "No app on this Mac opens .\(url.pathExtension) files. Install a player such as IINA or VLC, or choose one in Settings.")
                return
            }
            if !NSWorkspace.shared.open(url) { alert = String(localized: "The video could not be opened.") }
        }
    }

    func prioritize(_ t: Transfer, file: Int?) {
        guard !t.nextChangePending else { return }
        t.nextChangePending = true
        Task {
            defer { t.nextChangePending = false }
            if await engine.downloadNext(t.id, file: file) {
                t.snap.nextFile = file
                t.preferredVideo = file
                t.lastFileUpdate = .distantPast
            } else { alert = String(localized: "Could not change the file priority.") }
        }
    }

    func applyLimits(downloadKB: Int, uploadKB: Int) {
        UserDefaults.standard.set(downloadKB, forKey: "downloadLimitKB")
        UserDefaults.standard.set(uploadKB, forKey: "uploadLimitKB")
        Rules.shared.applyLimits()
    }

    /// Pauses or removes seeding transfers that met the sharing goal, once each: a transfer the
    /// person resumes afterwards is left alone.
    private func applySharingGoal(_ order: [Transfer]) {
        let goal = SharingGoal.current
        guard goal.enabled else { return }
        var handled = Set(UserDefaults.standard.stringArray(forKey: "goalHandled") ?? [])
        var changed = false
        for t in order where t.snap.state == .seeding && !t.snap.paused && !handled.contains(t.id) && goal.reached(t.snap) {
            if goal.remove { engine.remove(t.id, deleteFiles: false) } else { engine.pause(t.id) }
            handled.insert(t.id)
            changed = true
        }
        if changed { UserDefaults.standard.set(Array(handled.suffix(5000)), forKey: "goalHandled") }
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
