// Updates for the apps in Applications, from official sources only: the app's own Sparkle feed,
// the Mac App Store, and Homebrew's cask catalogue. Shoal shows what's new and downloads the
// developer's own file; it never changes an installed app.
//
// Requests go straight to each source: the app's update address, Apple's lookup service and
// formulae.brew.sh. Nothing about the Mac or its owner is sent beyond what those requests imply.

import AppKit
import Foundation
import Observation
import SwiftUI

// MARK: model

nonisolated struct InstalledApp: Codable, Sendable, Identifiable, Hashable {
    let path: String
    let name: String
    let bundleID: String
    /// CFBundleShortVersionString, what people see.
    let version: String
    /// CFBundleVersion, what Sparkle compares.
    let build: String
    let feed: URL?
    let fromAppStore: Bool
    var id: String { path }
    var url: URL { URL(fileURLWithPath: path) }
}

nonisolated struct AvailableUpdate: Codable, Sendable, Equatable {
    enum Source: String, Codable, Sendable { case sparkle, appStore, homebrew }
    let source: Source
    let version: String
    let notes: String?
    let notesURL: URL?
    /// The developer's own file, for downloading in Shoal.
    let download: URL?
    /// Where to read about it or get it by hand: the App Store page or the app's website.
    let page: URL?
    let date: Date?
}

nonisolated enum AppStatus: Codable, Sendable, Equatable {
    case update(AvailableUpdate)
    case current(AvailableUpdate.Source, String)
    case noSource
    case failed(String)
}

enum UpdateDownload: Equatable {
    case downloading
    case done(URL)
    case failed(String)
}

extension AvailableUpdate.Source {
    var title: LocalizedStringResource {
        switch self {
        case .sparkle: "Developer feed"
        case .appStore: "App Store"
        case .homebrew: "Homebrew"
        }
    }
}

// MARK: versions

/// Orders version strings the way Sparkle does: numbers numerically, "1.0b2" before "1.0",
/// "1.0.1" after "1.0".
nonisolated enum VersionOrder {
    enum Part: Equatable { case number(Int), text(String) }

    static func parts(_ raw: String) -> [Part] {
        var s = Substring(raw.trimmingCharacters(in: .whitespaces))
        if s.first == "v" || s.first == "V" { s = s.dropFirst() }
        var out: [Part] = []
        var current = ""
        var digits = false
        func flush() {
            guard !current.isEmpty else { return }
            out.append(digits ? .number(Int(current.prefix(18)) ?? 0) : .text(current.lowercased()))
            current = ""
        }
        for ch in s {
            let isDigit = ch.isASCII && ch.isNumber
            guard isDigit || ch.isLetter else { flush(); continue }
            if !current.isEmpty && isDigit != digits { flush() }
            digits = isDigit
            current.append(ch)
        }
        flush()
        return out
    }

    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let x = parts(a), y = parts(b)
        for (p, q) in zip(x, y) {
            switch (p, q) {
            case let (.number(m), .number(n)) where m != n: return m < n ? .orderedAscending : .orderedDescending
            case let (.text(m), .text(n)) where m != n: return m < n ? .orderedAscending : .orderedDescending
            case (.number, .text): return .orderedDescending
            case (.text, .number): return .orderedAscending
            default: continue
            }
        }
        guard x.count != y.count else { return .orderedSame }
        // Extra parts: a trailing "b1" or "beta" means older, a trailing number means newer.
        let longerIsA = x.count > y.count
        let extra = longerIsA ? x[y.count] : y[x.count]
        let longerIsNewer: Bool = if case .number = extra { true } else { false }
        return longerIsA == longerIsNewer ? .orderedDescending : .orderedAscending
    }

    static func isNewer(_ candidate: String, than installed: String) -> Bool {
        !parts(candidate).isEmpty && compare(candidate, installed) == .orderedDescending
    }
}

// MARK: checking

nonisolated enum UpdateChecker {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.httpAdditionalHeaders = ["User-Agent": "Shoal"]
        return URLSession(configuration: config)
    }()

    static var catalogueFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Shoal/homebrew-casks.json")
    }

    /// Apps directly in /Applications and ~/Applications, and one folder deep.
    @concurrent static func scan() async -> [InstalledApp] {
        let fm = FileManager.default
        let roots = [URL(fileURLWithPath: "/Applications"), fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        var bundles: [URL] = []
        for root in roots {
            let items = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
            for item in items {
                if item.pathExtension == "app" { bundles.append(item); continue }
                guard (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let inner = (try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                bundles += inner.filter { $0.pathExtension == "app" }
            }
        }
        var seen = Set<String>()
        return bundles.compactMap { url -> InstalledApp? in
            guard let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any],
                  let id = info["CFBundleIdentifier"] as? String, !seen.contains(url.path) else { return nil }
            seen.insert(url.path)
            let receipt = fm.fileExists(atPath: url.appendingPathComponent("Contents/_MASReceipt/receipt").path)
            // Apple's own apps update with macOS unless they came from the App Store.
            if id.hasPrefix("com.apple.") && !receipt { return nil }
            let short = (info["CFBundleShortVersionString"] as? String) ?? ""
            let build = (info["CFBundleVersion"] as? String) ?? short
            let feed = (info["SUFeedURL"] as? String).flatMap(URL.init(string:)).flatMap { ["https", "http"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
            let name = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String) ?? url.deletingPathExtension().lastPathComponent
            return InstalledApp(path: url.path, name: name, bundleID: id, version: short.isEmpty ? build : short,
                                build: build, feed: feed, fromAppStore: receipt)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    @concurrent static func check(_ app: InstalledApp, casks: CaskIndex?) async -> AppStatus {
        do {
            if app.fromAppStore { return try await appStore(app) }
            if let feed = app.feed {
                do { return try await sparkle(app, feed: feed) }
                catch { if let cask = casks?.match(app) { return homebrew(app, cask) } else { throw error } }
            }
            if let cask = casks?.match(app) { return homebrew(app, cask) }
            return .noSource
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func fetch(_ url: URL, limit: Int) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw VTError(message: String(localized: "The server answered \(http.statusCode)."))
        }
        guard data.count <= limit else { throw VTError(message: String(localized: "The answer was too large.")) }
        return data
    }

    // Sparkle appcast

    private static func sparkle(_ app: InstalledApp, feed: URL) async throws -> AppStatus {
        let data = try await fetch(feed, limit: 8 << 20)
        let items = AppcastParser.parse(data)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let system = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let usable = items.filter { item in
            item.channel == nil && (item.os == nil || item.os == "macos")
                && (item.minimumSystem.map { VersionOrder.compare($0, system) != .orderedDescending } ?? true)
                && (item.build ?? item.short) != nil
        }
        guard let best = usable.max(by: { VersionOrder.compare($0.build ?? $0.short!, $1.build ?? $1.short!) == .orderedAscending }) else {
            throw VTError(message: String(localized: "The update feed lists no versions for this Mac."))
        }
        let shown = best.short ?? best.build ?? ""
        // Sparkle compares build numbers when the feed has them.
        let newer = best.build.map { VersionOrder.isNewer($0, than: app.build) } ?? VersionOrder.isNewer(shown, than: app.version)
        guard newer else { return .current(.sparkle, shown) }
        return .update(AvailableUpdate(source: .sparkle, version: shown, notes: best.notes.map(plainText),
                                       notesURL: best.notesLink.flatMap(web), download: best.enclosure.flatMap(web),
                                       page: best.link.flatMap(web), date: best.date))
    }

    // Mac App Store

    private static func appStore(_ app: InstalledApp) async throws -> AppStatus {
        var parts = URLComponents(string: "https://itunes.apple.com/lookup")!
        parts.queryItems = [URLQueryItem(name: "bundleId", value: app.bundleID), URLQueryItem(name: "entity", value: "desktopSoftware")]
        if let region = Locale.current.region?.identifier, region.count == 2 {
            parts.queryItems?.append(URLQueryItem(name: "country", value: region.lowercased()))
        }
        let data = try await fetch(parts.url!, limit: 2 << 20)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = (json["results"] as? [[String: Any]])?.first,
              let version = result["version"] as? String else {
            return .noSource
        }
        guard VersionOrder.isNewer(version, than: app.version) else { return .current(.appStore, version) }
        let date = (result["currentVersionReleaseDate"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        return .update(AvailableUpdate(source: .appStore, version: version, notes: (result["releaseNotes"] as? String).map(plainText),
                                       notesURL: nil, download: nil,
                                       page: (result["trackViewUrl"] as? String).flatMap(URL.init(string:)).flatMap(web), date: date))
    }

    // Homebrew

    private static func homebrew(_ app: InstalledApp, _ cask: CaskIndex.Cask) -> AppStatus {
        guard VersionOrder.isNewer(cask.version, than: app.version) else { return .current(.homebrew, cask.version) }
        return .update(AvailableUpdate(source: .homebrew, version: cask.version, notes: nil, notesURL: nil,
                                       download: cask.url.flatMap(web), page: cask.homepage.flatMap(web), date: nil))
    }

    /// Homebrew's catalogue of apps, fetched at most once a day.
    @concurrent static func casks() async -> CaskIndex? {
        let file = catalogueFile
        let age = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { Date().timeIntervalSince($0) }
        if age == nil || age! > 86_400,
           let data = try? await fetch(URL(string: "https://formulae.brew.sh/api/cask.json")!, limit: 80 << 20) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        guard let data = try? Data(contentsOf: file) else { return nil }
        return CaskIndex(data)
    }

    // helpers

    /// Only web addresses are opened or downloaded.
    static func web(_ url: URL) -> URL? { ["https", "http"].contains(url.scheme?.lowercased() ?? "") ? url : nil }

    /// Release notes arrive as HTML; show them as plain text and never load anything they reference.
    static func plainText(_ html: String) -> String {
        var s = html
        for (pattern, replacement) in [(#"(?i)<li[^>]*>"#, "\n• "), (#"(?i)<br\s*/?>|</p>|</h\d>|</li>|</div>"#, "\n"), (#"<[^>]+>"#, "")] {
            s = s.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        for (entity, char) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&amp;", "&")] {
            s = s.replacingOccurrences(of: entity, with: char)
        }
        let lines = s.components(separatedBy: .newlines)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
        let text = lines.joined(separator: "\n")
        return text.count > 3000 ? String(text.prefix(3000)) + "…" : text
    }
}

/// Homebrew casks keyed by bundle ID and by the file name the app is installed under. A name that
/// several casks share is never matched, and neither is a cask that names a different bundle ID.
nonisolated struct CaskIndex: Sendable {
    struct Cask: Sendable {
        let version: String
        let homepage: URL?
        let url: URL?
        /// Bundle IDs the cask quits on uninstall; empty when it names none.
        let bundles: Set<String>
    }
    private var byBundle: [String: Cask] = [:]
    private var byApp: [String: Cask] = [:]
    private var ambiguous: Set<String> = []

    init?(_ data: Data) {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        for entry in list {
            // Variants such as "telegram@beta" would shadow the stable cask.
            guard let token = entry["token"] as? String, !token.contains("@"),
                  (entry["deprecated"] as? Bool) != true, (entry["disabled"] as? Bool) != true,
                  let raw = entry["version"] as? String, raw != "latest" else { continue }
            let artifacts = entry["artifacts"] as? [[String: Any]] ?? []
            var bundles = Set<String>()
            for artifact in artifacts {
                for case let step as [String: Any] in artifact["uninstall"] as? [Any] ?? [] {
                    if let id = step["quit"] as? String { bundles.insert(id) }
                    for case let id as String in step["quit"] as? [Any] ?? [] { bundles.insert(id) }
                }
            }
            let cask = Cask(version: String(raw.split(separator: ",").first ?? Substring(raw)),
                            homepage: (entry["homepage"] as? String).flatMap(URL.init(string:)),
                            url: (entry["url"] as? String).flatMap(URL.init(string:)), bundles: bundles)
            for id in bundles where byBundle[id] == nil { byBundle[id] = cask }
            for artifact in artifacts {
                guard let app = artifact["app"] as? [Any], let source = app.first as? String else { continue }
                // ["Telegram.app", {"target": "Telegram Desktop.app"}] installs as "Telegram Desktop.app".
                let target = app.dropFirst().compactMap { ($0 as? [String: Any])?["target"] as? String }.first
                let name = ((target ?? source) as NSString).lastPathComponent.lowercased()
                if byApp[name] != nil { ambiguous.insert(name) } else { byApp[name] = cask }
            }
        }
    }

    func match(_ app: InstalledApp) -> Cask? {
        if let cask = byBundle[app.bundleID] { return cask }
        let name = (app.path as NSString).lastPathComponent.lowercased()
        guard !ambiguous.contains(name), let cask = byApp[name] else { return nil }
        return cask.bundles.isEmpty || cask.bundles.contains(app.bundleID) ? cask : nil
    }
}

/// Reads the newest-looking items of a Sparkle appcast.
nonisolated final class AppcastParser: NSObject, XMLParserDelegate {
    struct Item {
        var title: String?
        var build: String?
        var short: String?
        var notes: String?
        var notesLink: URL?
        var link: URL?
        var enclosure: URL?
        var minimumSystem: String?
        var channel: String?
        var os: String?
        var date: Date?
    }

    private var items: [Item] = []
    private var current: Item?
    private var text = ""

    static func parse(_ data: Data) -> [Item] {
        let delegate = AppcastParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        parser.parse()
        return delegate.items
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        text = ""
        if name == "item" { current = Item(); return }
        guard current != nil else { return }
        if name == "enclosure" {
            // The first enclosure for macOS wins; deltas and other systems are ignored.
            let os = attributes["sparkle:os"]?.lowercased()
            guard current?.enclosure == nil, os == nil || os == "macos" else { return }
            guard var item = current else { return }
            item.enclosure = attributes["url"].flatMap(URL.init(string:))
            item.build = item.build ?? attributes["sparkle:version"]
            item.short = item.short ?? attributes["sparkle:shortVersionString"]
            item.minimumSystem = item.minimumSystem ?? attributes["sparkle:minimumSystemVersion"]
            item.os = os
            current = item
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, foundCDATA data: Data) { text += String(decoding: data, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        if name == "item" {
            if let current { items.append(current) }
            current = nil
            return
        }
        guard current != nil, !value.isEmpty else { return }
        switch name {
        case "title": current?.title = value
        case "sparkle:version": current?.build = value
        case "sparkle:shortVersionString": current?.short = value
        case "sparkle:minimumSystemVersion": current?.minimumSystem = value
        case "sparkle:channel": current?.channel = value
        case "sparkle:releaseNotesLink" where current?.notesLink == nil: current?.notesLink = URL(string: value)
        case "description": current?.notes = value
        case "link": current?.link = URL(string: value)
        case "pubDate": current?.date = Self.rfc822.date(from: value)
        default: break
        }
    }

    private static let rfc822: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return f
    }()
}

// MARK: state

@MainActor @Observable
final class AppUpdates {
    static let shared = AppUpdates()

    var showWindow = false
    /// App Updates is a beta: hidden, and never checking, until it is turned on in Settings.
    static let enabledKey = "betaAppUpdates"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    private(set) var apps: [InstalledApp] = []
    private(set) var status: [String: AppStatus] = [:]
    private(set) var checking = false
    private(set) var checked = 0
    private(set) var lastCheck: Date?
    private(set) var downloads: [String: UpdateDownload] = [:]
    /// Versions the person chose to skip, by bundle ID.
    private(set) var skipped: [String: String]
    @ObservationIgnored private var timer: Timer?

    private static var stateFile: URL { Store.stateDirectory.appendingPathComponent("app-updates.json") }
    private struct Saved: Codable { var apps: [InstalledApp]; var status: [String: AppStatus]; var date: Date }

    private init() {
        skipped = UserDefaults.standard.dictionary(forKey: "skippedUpdates") as? [String: String] ?? [:]
        if let data = try? Data(contentsOf: Self.stateFile), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            apps = saved.apps
            status = saved.status
            lastCheck = saved.date
        }
    }

    var autoCheck: Bool {
        get { UserDefaults.standard.bool(forKey: "appUpdatesAuto") }
        set { UserDefaults.standard.set(newValue, forKey: "appUpdatesAuto"); start() }
    }

    func update(for app: InstalledApp) -> AvailableUpdate? {
        guard case .update(let u) = status[app.id], skipped[app.bundleID] != u.version else { return nil }
        return u
    }

    var available: [InstalledApp] { apps.filter { update(for: $0) != nil } }
    var current: [InstalledApp] { apps.filter { if case .current = status[$0.id] { true } else if case .update = status[$0.id] { update(for: $0) == nil } else { false } } }
    var unknown: [InstalledApp] { apps.filter { if case .noSource = status[$0.id] { true } else if case .failed = status[$0.id] { true } else { status[$0.id] == nil } } }

    /// Starts the daily background check when it is on.
    func start() {
        timer?.invalidate()
        timer = nil
        guard Self.enabled, autoCheck else { return }
        checkIfStale(after: 86_400)
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            MainActor.assumeIsolated { AppUpdates.shared.checkIfStale(after: 86_400) }
        }
    }

    func checkIfStale(after interval: TimeInterval = 6 * 3600) {
        if lastCheck.map({ Date().timeIntervalSince($0) > interval }) ?? true { check() }
    }

    func check() {
        guard !checking else { return }
        checking = true
        checked = 0
        Task {
            defer { checking = false }
            let found = await UpdateChecker.scan()
            apps = found
            status = status.filter { key, _ in found.contains { $0.id == key } }
            let casks = await UpdateChecker.casks()
            await withTaskGroup(of: (String, AppStatus).self) { group in
                var pending = found[...]
                for _ in 0..<6 {
                    guard let app = pending.popFirst() else { break }
                    group.addTask { (app.id, await UpdateChecker.check(app, casks: casks)) }
                }
                for await (id, result) in group {
                    status[id] = result
                    checked += 1
                    if let app = pending.popFirst() {
                        group.addTask { (app.id, await UpdateChecker.check(app, casks: casks)) }
                    }
                }
            }
            lastCheck = Date()
            save()
        }
    }

    func skip(_ app: InstalledApp) {
        guard case .update(let u) = status[app.id] else { return }
        skipped[app.bundleID] = u.version
        UserDefaults.standard.set(skipped, forKey: "skippedUpdates")
    }

    /// Downloads the developer's file into the download folder, marked as downloaded from the web
    /// so Gatekeeper checks it on first open, then looks it up on VirusTotal when a key is set.
    func download(_ app: InstalledApp) {
        guard let u = update(for: app), let source = u.download, downloads[app.id] != .downloading else { return }
        guard source.scheme?.lowercased() == "https" else {
            NSWorkspace.shared.open(source)
            return
        }
        downloads[app.id] = .downloading
        let folder = Store.shared.downloadFolder
        Task {
            do {
                let file = try await Self.fetchFile(source, into: folder, fallbackName: "\(app.name) \(u.version)")
                downloads[app.id] = .done(file)
                if VirusTotal.shared.hasKey { VirusTotal.shared.check(file) }
            } catch {
                downloads[app.id] = .failed(error.localizedDescription)
            }
        }
    }

    @concurrent private static func fetchFile(_ source: URL, into folder: URL, fallbackName: String) async throws -> URL {
        let (temp, response) = try await UpdateChecker.session.download(from: source)
        defer { try? FileManager.default.removeItem(at: temp) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw VTError(message: String(localized: "The server answered \(http.statusCode)."))
        }
        // Keep only a plain file name from the server, never a path.
        var name = (response.suggestedFilename ?? source.lastPathComponent).replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        if name.isEmpty || name.hasPrefix(".") { name = fallbackName }
        var target = folder.appendingPathComponent(name)
        var n = 2
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
            n += 1
        }
        try FileManager.default.moveItem(at: temp, to: target)
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload,
                                       kLSQuarantineAgentNameKey as String: "Shoal",
                                       kLSQuarantineDataURLKey as String: source.absoluteString]
        try? target.setResourceValues(values)
        return target
    }

    private func save() {
        guard let date = lastCheck, let data = try? JSONEncoder().encode(Saved(apps: apps, status: status, date: date)) else { return }
        try? FileManager.default.createDirectory(at: Self.stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.stateFile, options: .atomic)
    }
}

// MARK: views

struct AppUpdatesView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var expanded: InstalledApp.ID?
    @State private var showCurrent = false
    @State private var showUnknown = false

    var body: some View {
        let updates = AppUpdates.shared
        let available = updates.available
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("App Updates").font(.title2.weight(.semibold))
                Text("Shoal compares the apps in Applications with their developer's update feed, the Mac App Store and Homebrew. Downloads come from the developer's own address.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                if updates.checking {
                    ProgressView(value: Double(updates.checked), total: Double(max(1, updates.apps.count)))
                        .progressViewStyle(.linear).tint(ShoalPalette.ink).frame(maxWidth: 220)
                    Text(updates.apps.isEmpty ? String(localized: "Looking for apps…")
                         : String(localized: "Checked \(updates.checked) of \(updates.apps.count)"))
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                } else if let last = updates.lastCheck {
                    Text("Checked \(last, format: .relative(presentation: .named)) · \(updates.apps.count) apps")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button(updates.checking ? "Checking…" : "Check Now") { updates.check() }
                    .buttonStyle(ShoalButtonStyle(prominent: available.isEmpty, busy: updates.checking))
                    .disabled(updates.checking)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if available.isEmpty {
                        Text(updates.lastCheck == nil && !updates.checking ? "Not checked yet." : updates.checking ? "Checking…" : "Everything is up to date.")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 90)
                    } else {
                        sectionTitle(String(localized: "Updates · \(available.count)"))
                        ForEach(available) { app in
                            AppUpdateRow(app: app, expanded: expanded == app.id) {
                                withAnimation(ShoalMotion.panel) { expanded = expanded == app.id ? nil : app.id }
                            }
                            if app.id != available.last?.id { Divider().padding(.leading, 56) }
                        }
                    }
                    let current = updates.current
                    if !current.isEmpty {
                        Divider()
                        disclosure(String(localized: "Up to date · \(current.count)"), open: $showCurrent) {
                            ForEach(current) { app in SimpleAppRow(app: app, detail: currentDetail(app)) }
                        }
                    }
                    let unknown = updates.unknown
                    if !unknown.isEmpty && updates.lastCheck != nil {
                        Divider()
                        disclosure(String(localized: "Can't check · \(unknown.count)"), open: $showUnknown) {
                            Text("These apps have no update feed Shoal can read and aren't in the App Store or Homebrew, or their source didn't answer.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 14).padding(.bottom, 6)
                            ForEach(unknown) { app in SimpleAppRow(app: app, detail: unknownDetail(app)) }
                        }
                    }
                }
            }
            .frame(minHeight: 200, maxHeight: 440)
            .shoalBox()

            HStack {
                Toggle("Check once a day", isOn: Binding(get: { updates.autoCheck }, set: { updates.autoCheck = $0 }))
                    .toggleStyle(.checkbox)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(ShoalButtonStyle())
            }
        }
        .padding(24)
        .frame(width: 640)
        .onAppear { updates.checkIfStale() }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)
    }

    private func disclosure<Content: View>(_ title: String, open: Binding<Bool>, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(ShoalMotion.panel) { open.wrappedValue.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(open.wrappedValue ? 90 : 0))
                    Text(title).font(.callout.weight(.semibold))
                    Spacer()
                }
                .foregroundStyle(.secondary).padding(.horizontal, 14).frame(height: 34).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(Text(open.wrappedValue ? "Expanded" : "Collapsed"))
            if open.wrappedValue { content() }
        }
    }

    private func currentDetail(_ app: InstalledApp) -> String {
        if case .current(let source, _) = AppUpdates.shared.status[app.id] {
            return "\(app.version) · \(String(localized: source.title))"
        }
        if let skipped = AppUpdates.shared.skipped[app.bundleID] {
            return String(localized: "\(app.version) · skipped \(skipped)")
        }
        return app.version
    }

    private func unknownDetail(_ app: InstalledApp) -> String {
        if case .failed(let message) = AppUpdates.shared.status[app.id] { return "\(app.version) · \(message)" }
        return app.version
    }
}

private struct AppIcon: View {
    let path: String
    var size: CGFloat = 32
    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().interpolation(.high)
            .frame(width: size, height: size).accessibilityHidden(true)
    }
}

private struct SimpleAppRow: View {
    let app: InstalledApp
    let detail: String
    var body: some View {
        HStack(spacing: 10) {
            AppIcon(path: app.path, size: 20)
            Text(app.name).lineLimit(1)
            Spacer(minLength: 8)
            Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal, 14).frame(height: 30)
    }
}

private struct AppUpdateRow: View {
    let app: InstalledApp
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        let updates = AppUpdates.shared
        if let u = updates.update(for: app) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    AppIcon(path: app.path)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name).font(.body.weight(.medium)).lineLimit(1)
                        Text(summary(u)).font(.callout).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
                    }
                    Spacer(minLength: 8)
                    if u.notes != nil || u.notesURL != nil {
                        Button { toggle() } label: {
                            Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                                .rotationEffect(.degrees(expanded ? 180 : 0)).frame(width: 22, height: 22).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("What's new")
                        .accessibilityLabel(Text(expanded ? "Hide what's new in \(app.name)" : "Show what's new in \(app.name)"))
                    }
                    action(u)
                }
                if expanded {
                    VStack(alignment: .leading, spacing: 8) {
                        if let notes = u.notes, !notes.isEmpty {
                            ScrollView {
                                Text(notes).font(.callout).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 160)
                        }
                        HStack(spacing: 14) {
                            if let link = u.notesURL { Link("Release Notes", destination: link) }
                            if let page = u.page, u.source != .appStore { Link("Website", destination: page) }
                        }
                        .font(.callout).foregroundStyle(.primary).underline()
                    }
                    .padding(.leading, 44)
                    .transition(.opacity)
                }
                if case .done(let file) = updates.downloads[app.id] {
                    VTFileRow(file: file).padding(.leading, 44)
                }
                if case .failed(let message) = updates.downloads[app.id] {
                    Text(message).font(.callout).foregroundStyle(.red).padding(.leading, 44)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .contextMenu {
                Button("Skip This Version") { updates.skip(app) }
                Button("Show App in Finder") { NSWorkspace.shared.activateFileViewerSelecting([app.url]) }
                if let link = u.download {
                    Button("Copy Download Link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(link.absoluteString, forType: .string)
                    }
                }
            }
        }
    }

    private func summary(_ u: AvailableUpdate) -> String {
        var parts = ["\(app.version) → \(u.version)", String(localized: u.source.title)]
        if let date = u.date { parts.append(date.formatted(date: .abbreviated, time: .omitted)) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func action(_ u: AvailableUpdate) -> some View {
        let updates = AppUpdates.shared
        switch updates.downloads[app.id] {
        case .downloading:
            Button {} label: { HStack(spacing: 6) { BusySpinner(); Text("Downloading…") } }
                .buttonStyle(ShoalButtonStyle(busy: true)).disabled(true)
        case .done(let file):
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                .buttonStyle(ShoalButtonStyle(prominent: true))
        default:
            if u.source == .appStore, let page = u.page {
                Button("App Store") { NSWorkspace.shared.open(page) }.buttonStyle(ShoalButtonStyle(prominent: true))
                    .accessibilityLabel(Text("Open \(app.name) in the App Store"))
            } else if u.download != nil {
                Button(updates.downloads[app.id] == nil ? "Download" : "Retry") { updates.download(app) }
                    .buttonStyle(ShoalButtonStyle(prominent: true))
                    .accessibilityLabel(Text("Download \(app.name) \(u.version)"))
            } else if let page = u.page {
                Button("Website") { NSWorkspace.shared.open(page) }.buttonStyle(ShoalButtonStyle())
            }
        }
    }
}
