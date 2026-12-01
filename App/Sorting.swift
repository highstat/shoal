// Moves finished downloads to where they belong: films to Movies, series into a folder per show
// and season, music to Music, apps to a folder of their own. Transfers keep sharing from the new place.

import Foundation

enum SortTarget: String, CaseIterable, Identifiable {
    case films, series, music, apps
    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .films: "Films"
        case .series: "Series"
        case .music: "Music"
        case .apps: "Apps and systems"
        }
    }

    var defaultsKey: String { "sortFolder." + rawValue }

    var defaultFolder: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch self {
        case .films: return home.appendingPathComponent("Movies", isDirectory: true)
        case .series: return home.appendingPathComponent("Movies/TV Shows", isDirectory: true)
        case .music: return home.appendingPathComponent("Music", isDirectory: true)
        case .apps: return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Apps", isDirectory: true)
        }
    }

    var folder: URL {
        UserDefaults.standard.string(forKey: defaultsKey).map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultFolder
    }

    init?(_ kind: Kind) {
        switch kind {
        case .films: self = .films
        case .series: self = .series
        case .music: self = .music
        case .apps: self = .apps
        case .other: return nil
        }
    }
}

enum EpisodeName {
    /// "The.Show.S02E05.1080p" → ("The Show", 2); "Show Season 3" → ("Show", 3); otherwise the cleaned name.
    static func parse(_ name: String) -> (show: String, season: Int?) {
        let patterns = [#"^(.+?)[ ._\-\[\(]+[Ss](\d{1,2})(?:[Ee]\d{1,3}|\b)"#,
                        #"^(.+?)[ ._\-\[\(]+(?:Season|Сезон)[ ._\-]*(\d{1,2})"#,
                        #"^(.+?)[ ._\-\[\(]+(\d{1,2})[xх]\d{1,3}\b"#]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
                  let showRange = Range(match.range(at: 1), in: name),
                  let seasonRange = Range(match.range(at: 2), in: name) else { continue }
            return (clean(String(name[showRange])), Int(name[seasonRange]))
        }
        return (clean(name), nil)
    }

    static func clean(_ raw: String) -> String {
        // Path separators go first, so a torrent name can never walk out of the series folder.
        var s = raw.replacingOccurrences(of: "/", with: " ").replacingOccurrences(of: ":", with: " ")
            .replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ")
        if let bracket = s.firstIndex(where: { "[(".contains($0) }) { s = String(s[..<bracket]) }
        s = s.split(separator: " ").joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "-")))
        return s.isEmpty ? "Unknown" : s
    }
}

extension Store {
    static var sortingEnabled: Bool { UserDefaults.standard.bool(forKey: "sortFinished") }

    /// The folder a finished transfer should move to, or nil to leave it where it is.
    func sortDestination(name: String, kind: Kind) -> URL? {
        guard let target = SortTarget(kind) else { return nil }
        guard target == .series else { return target.folder }
        let episode = EpisodeName.parse(name)
        var folder = target.folder.appendingPathComponent(episode.show, isDirectory: true)
        if let season = episode.season {
            folder.appendPathComponent("Season \(season)", isDirectory: true)  // media libraries expect English
        }
        return folder
    }

    /// Moves a finished download into its sorted folder when sorting applies, waits until the files
    /// are there, and returns the folder the download is in afterwards.
    func sortFinished(_ snap: TransferSnapshot) async -> URL {
        let original = URL(fileURLWithPath: snap.savePath, isDirectory: true)
        guard Self.sortingEnabled, snap.trust != .blocked else { return original }
        // Only downloads that landed in the default folder; a folder picked by hand stays put.
        let saved = original.standardizedFileURL.resolvingSymlinksInPath().path
        let inbox = downloadFolder.standardizedFileURL.resolvingSymlinksInPath().path
        guard saved == inbox else { return original }
        var sorted = Set(UserDefaults.standard.stringArray(forKey: "sortedTransfers") ?? [])
        guard !sorted.contains(snap.id) else { return original }
        let kind: Kind
        if let known = transfer(snap.id)?.kind { kind = known }
        else { kind = Kind.classify(name: snap.name, files: await engine.files(of: snap.id)) }
        guard let folder = sortDestination(name: snap.name, kind: kind) else { return original }
        do {
            try await engine.moveStorage(snap.id, to: folder)
            sorted.insert(snap.id)
            UserDefaults.standard.set(Array(sorted.suffix(2000)), forKey: "sortedTransfers")
            transfer(snap.id)?.sortedTo = folder
            // libtorrent moves in the background; the snapshot's save path changes when it is done.
            let target = folder.standardizedFileURL.resolvingSymlinksInPath().path
            for _ in 0..<1800 {
                if let t = transfer(snap.id),
                   URL(fileURLWithPath: t.snap.savePath).standardizedFileURL.resolvingSymlinksInPath().path == target,
                   t.snap.state != .checking { return folder }
                if transfer(snap.id) == nil { return folder }
                try? await Task.sleep(for: .seconds(1))
            }
            return folder
        } catch {
            alert = String(localized: "Couldn't move “\(snap.name)” to \(folder.path): \(error.localizedDescription)")
            return original
        }
    }
}
