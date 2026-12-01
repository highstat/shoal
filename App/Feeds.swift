// RSS and Atom subscriptions: new items that match a feed's filter are added automatically and go
// through the same contents check as everything else. Existing items are never downloaded when a
// feed is added; only what appears afterwards.

import Foundation
import Observation
import SwiftUI

nonisolated struct FeedItem: Sendable, Equatable, Identifiable {
    let id: String          // guid, or the link
    let title: String
    let source: String      // magnet link or .torrent address
    let date: Date?
}

nonisolated struct Feed: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var url: String
    var title: String
    /// Words that must all appear in an item's title; a word starting with "-" must not.
    var filter: String
    var enabled = true
    var seen: [String] = []
    var lastChecked: Date?
    var lastError: String?
    var downloaded = 0

    func matches(_ title: String) -> Bool {
        let haystack = title.lowercased()
        for word in filter.lowercased().split(whereSeparator: \.isWhitespace) {
            if word.hasPrefix("-") {
                let banned = word.dropFirst()
                if !banned.isEmpty && haystack.contains(banned) { return false }
            } else if !haystack.contains(word) {
                return false
            }
        }
        return true
    }
}

@MainActor @Observable
final class Feeds {
    static let shared = Feeds()

    private(set) var feeds: [Feed] = []
    /// The latest items of each feed, for the preview in the Feeds window.
    private(set) var latest: [Feed.ID: [FeedItem]] = [:]
    private(set) var checking: Set<Feed.ID> = []
    var showWindow = false

    @ObservationIgnored private var timer: Timer?
    static let interval: TimeInterval = 30 * 60
    private static var file: URL { Store.stateDirectory.appendingPathComponent("feeds.json") }

    private init() {}

    func start() {
        guard timer == nil else { return }
        if let data = try? Data(contentsOf: Self.file), let saved = try? JSONDecoder().decode([Feed].self, from: data) {
            feeds = saved
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in await Feeds.shared.checkDue() }
        }
        Task { await checkDue() }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(feeds).write(to: Self.file, options: .atomic)
    }

    /// Fetches the feed once to validate it, and marks everything already in it as seen.
    func add(url raw: String, filter: String) async throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw EngineError(message: String(localized: "Enter an http or https feed address."))
        }
        guard !feeds.contains(where: { $0.url == trimmed }) else {
            throw EngineError(message: String(localized: "This feed is already added."))
        }
        let parsed = try await Self.fetch(url)
        var feed = Feed(url: trimmed, title: parsed.title ?? url.host() ?? trimmed, filter: filter)
        feed.seen = parsed.items.map(\.id)
        feed.lastChecked = Date()
        feeds.append(feed)
        latest[feed.id] = parsed.items
        save()
    }

    func remove(_ feed: Feed) {
        feeds.removeAll { $0.id == feed.id }
        latest[feed.id] = nil
        save()
    }

    func update(_ feed: Feed) {
        guard let i = feeds.firstIndex(where: { $0.id == feed.id }) else { return }
        feeds[i].filter = feed.filter
        feeds[i].enabled = feed.enabled
        save()
    }

    func checkDue() async {
        let now = Date()
        for feed in feeds where feed.enabled && now.timeIntervalSince(feed.lastChecked ?? .distantPast) >= Self.interval {
            await check(feed.id)
        }
    }

    func check(_ id: Feed.ID) async {
        guard let feed = feeds.first(where: { $0.id == id }), !checking.contains(id), let url = URL(string: feed.url) else { return }
        checking.insert(id)
        defer { checking.remove(id) }
        do {
            let parsed = try await Self.fetch(url)
            latest[id] = parsed.items
            guard let i = feeds.firstIndex(where: { $0.id == id }) else { return }
            var seen = Set(feeds[i].seen)
            let fresh = parsed.items.filter { !seen.contains($0.id) }
            for item in fresh.reversed() {
                seen.insert(item.id)
                guard feeds[i].enabled, feeds[i].matches(item.title) else { continue }
                if await Self.download(item) { feeds[i].downloaded += 1 }
            }
            // Keep the memory bounded but larger than any feed's window.
            feeds[i].seen = Array(parsed.items.map(\.id) + feeds[i].seen.filter { id in !parsed.items.contains { $0.id == id } }).prefix(1000).map { $0 }
            feeds[i].lastChecked = Date()
            feeds[i].lastError = nil
        } catch {
            if let i = feeds.firstIndex(where: { $0.id == id }) {
                feeds[i].lastChecked = Date()
                feeds[i].lastError = error.localizedDescription
            }
        }
        save()
    }

    /// Adds an item straight to the queue. The engine still holds it until its file list passes the check.
    private static func download(_ item: FeedItem) async -> Bool {
        let store = Store.shared
        do {
            if item.source.lowercased().hasPrefix("magnet:") {
                _ = try await store.engine.addMagnet(item.source, saveTo: store.downloadFolder)
            } else if let url = URL(string: item.source), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                let (data, response) = try await URLSession.shared.data(from: url)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return false }
                guard data.count < 20 * 1024 * 1024, data.first == UInt8(ascii: "d") else { return false }
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".torrent")
                try data.write(to: file)
                defer { try? FileManager.default.removeItem(at: file) }
                _ = try await store.engine.addTorrentFile(file, saveTo: store.downloadFolder)
            } else {
                return false
            }
            return true
        } catch {
            return false
        }
    }

    @concurrent nonisolated static func fetch(_ url: URL) async throws -> (title: String?, items: [FeedItem]) {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("Shoal", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw EngineError(message: String(localized: "The feed answered \(http.statusCode)."))
        }
        guard data.count < 10 * 1024 * 1024 else { throw EngineError(message: String(localized: "The feed is too large.")) }
        let parser = FeedParser(data: data)
        guard parser.parse() else { throw EngineError(message: String(localized: "This address isn't an RSS or Atom feed.")) }
        return (parser.title, parser.items)
    }
}

/// Reads RSS 2.0 and Atom. A torrent source is taken from, in order: a magnet link in any field,
/// a torrent enclosure, torznab's magneturl, or a link ending in .torrent.
nonisolated final class FeedParser: NSObject, XMLParserDelegate {
    private let parser: XMLParser
    private(set) var title: String?
    private(set) var items: [FeedItem] = []
    private var sawFeed = false

    private var inItem = false
    private var path: [String] = []
    private var text = ""
    private var item: [String: String] = [:]
    private var links: [String] = []

    init(data: Data) {
        parser = XMLParser(data: data)
        super.init()
        parser.delegate = self
        parser.shouldResolveExternalEntities = false
    }

    func parse() -> Bool { parser.parse() && sawFeed }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        let element = name.lowercased()
        path.append(element)
        text = ""
        if element == "rss" || element == "feed" || element == "rdf:rdf" { sawFeed = true }
        if element == "item" || element == "entry" {
            inItem = true; item = [:]; links = []
        }
        guard inItem else { return }
        if element == "enclosure", let url = attributes["url"] {
            if (attributes["type"] ?? "").contains("bittorrent") || url.lowercased().hasPrefix("magnet:") { links.insert(url, at: 0) }
            else { links.append(url) }
        }
        if element == "link", let href = attributes["href"] { links.append(href) }
        if (element == "torznab:attr" || element == "newznab:attr"), attributes["name"]?.lowercased() == "magneturl", let value = attributes["value"] {
            links.insert(value, at: 0)
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, foundCDATA data: Data) { text += String(decoding: data, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let element = name.lowercased()
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { path.removeLast(); text = "" }
        if !inItem {
            if element == "title", title == nil, !value.isEmpty { title = value }
            return
        }
        switch element {
        case "title", "guid", "id", "pubdate", "published", "updated", "description", "summary", "content":
            if item[element] == nil { item[element] = value }
        case "link":
            if !value.isEmpty { links.append(value) }
        case "item", "entry":
            inItem = false
            finishItem()
        default:
            if element.hasSuffix("magneturi") || element.hasSuffix("magnet") { links.insert(value, at: 0) }
        }
    }

    private func finishItem() {
        let fields = [item["guid"], item["id"], item["description"], item["summary"], item["content"]].compactMap { $0 }
        let embedded = fields.compactMap { field -> String? in
            guard let range = field.range(of: #"magnet:\?[^\s"'<>]+"#, options: .regularExpression) else { return nil }
            return String(field[range]).replacingOccurrences(of: "&amp;", with: "&")
        }
        let candidates = links.filter { $0.lowercased().hasPrefix("magnet:") } + embedded
            + links.filter { !$0.lowercased().hasPrefix("magnet:") }
        guard let source = candidates.first(where: { link in
            let lower = link.lowercased()
            return lower.hasPrefix("magnet:") || lower.contains(".torrent") || lower.contains("/download")
        }) ?? links.first else { return }
        let title = item["title"] ?? source
        let id = item["guid"] ?? item["id"] ?? source
        let dateText = item["pubdate"] ?? item["published"] ?? item["updated"]
        items.append(FeedItem(id: id, title: title, source: source, date: dateText.flatMap(Self.date)))
    }

    private static func date(_ text: String) -> Date? {
        if let d = try? Date(text, strategy: .iso8601) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for format in ["EEE, dd MMM yyyy HH:mm:ss Z", "EEE, dd MMM yyyy HH:mm:ss zzz", "dd MMM yyyy HH:mm:ss Z"] {
            f.dateFormat = format
            if let d = f.date(from: text) { return d }
        }
        return nil
    }
}

// MARK: window

struct FeedsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var url = ""
    @State private var filter = ""
    @State private var adding = false
    @State private var error: String?
    @State private var selection: Feed.ID?

    var body: some View {
        let feeds = Feeds.shared
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Feeds").font(.title2.weight(.semibold))
                Text("New items that match a feed's filter download automatically and still pass the contents check. Items already in a feed are skipped.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                TextField("Feed address (RSS or Atom)", text: $url).textFieldStyle(.roundedBorder)
                HStack(spacing: 8) {
                    TextField("Filter: words to match, -word to exclude", text: $filter).textFieldStyle(.roundedBorder)
                    Button {
                        Task { await add() }
                    } label: {
                        HStack(spacing: 6) {
                            if adding { BusySpinner() }
                            Text(adding ? "Adding…" : "Add Feed")
                        }
                        .frame(minWidth: 84)
                    }
                    .buttonStyle(ShoalButtonStyle(prominent: true, busy: adding))
                    .disabled(adding || url.trimmingCharacters(in: .whitespaces).isEmpty)
                    .keyboardShortcut(.defaultAction)
                }
                if let error { Text(error).foregroundStyle(.red).font(.callout) }
            }

            if feeds.feeds.isEmpty {
                Text("No feeds yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(feeds.feeds) { feed in
                            FeedRow(feed: feed, expanded: selection == feed.id) {
                                selection = selection == feed.id ? nil : feed.id
                            }
                            if feed.id != feeds.feeds.last?.id { Divider() }
                        }
                    }
                }
                .frame(minHeight: 160, maxHeight: 360)
                .shoalBox()
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(ShoalButtonStyle())
            }
        }
        .padding(24)
        .frame(width: 600)
    }

    private func add() async {
        adding = true
        error = nil
        defer { adding = false }
        do {
            try await Feeds.shared.add(url: url, filter: filter)
            url = ""
            filter = ""
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct FeedRow: View {
    let feed: Feed
    let expanded: Bool
    let toggle: () -> Void
    @State private var filter = ""

    var body: some View {
        let feeds = Feeds.shared
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Toggle("", isOn: Binding(get: { feed.enabled }, set: { on in
                    var f = feed; f.enabled = on; feeds.update(f)
                }))
                .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                .accessibilityLabel(Text("Enabled") + Text(", ") + Text(feed.title))
                Button(action: toggle) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(feed.title).font(.body.weight(.medium)).lineLimit(1)
                        Text(status).font(.caption).foregroundStyle(feed.lastError == nil ? Color.secondary : Color.red).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if feeds.checking.contains(feed.id) { BusySpinner().foregroundStyle(.secondary) }
                Button("Check Now") { Task { await feeds.check(feed.id) } }
                    .buttonStyle(ShoalButtonStyle()).controlSize(.small)
                    .disabled(feeds.checking.contains(feed.id))
                Button { feeds.remove(feed) } label: { Image(systemName: "trash") }
                    .buttonStyle(ShoalButtonStyle()).controlSize(.small)
                    .accessibilityLabel(Text("Remove") + Text(", ") + Text(feed.title))
            }
            if expanded {
                HStack {
                    TextField("Filter", text: $filter).textFieldStyle(.roundedBorder)
                        .onSubmit { var f = feed; f.filter = filter; feeds.update(f) }
                    Button("Save") { var f = feed; f.filter = filter; feeds.update(f) }
                        .buttonStyle(ShoalButtonStyle()).controlSize(.small)
                }
                let items = feeds.latest[feed.id] ?? []
                if items.isEmpty {
                    Text("Check the feed to preview its items.").font(.caption).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(items.prefix(8)) { item in
                            let match = Feed(url: feed.url, title: feed.title, filter: filter).matches(item.title)
                            HStack(spacing: 6) {
                                Image(systemName: match ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(match ? ShoalPalette.ink : ShoalPalette.muted).font(.caption)
                                Text(item.title).font(.caption).lineLimit(1).truncationMode(.middle)
                                    .foregroundStyle(match ? ShoalPalette.ink : ShoalPalette.muted)
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .onAppear { filter = feed.filter }
        .onChange(of: expanded) { if expanded { filter = feed.filter } }
    }

    private var status: String {
        if let error = feed.lastError { return error }
        let filterText = feed.filter.isEmpty ? String(localized: "every new item") : "“\(feed.filter)”"
        let checked = feed.lastChecked.map { String(localized: "checked \($0.formatted(.relative(presentation: .named)))") } ?? ""
        return [String(localized: "Downloads \(filterText)"), String(localized: "\(feed.downloaded) added"), checked]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
