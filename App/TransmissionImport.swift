import AppKit
import SwiftUI

nonisolated struct TransmissionLibrary {
    struct Entry: Identifiable, Sendable {
        let source: URL
        let torrent: TorrentMetadata
        var folder: URL?
        var id: String { torrent.hash }
    }

    let entries: [Entry]
    let skipped: Int

    static var defaultLocation: URL {
        #if DEBUG
        if let root = ProcessInfo.processInfo.environment["SHOAL_TEST_ROOT"] {
            return URL(fileURLWithPath: root).appendingPathComponent("Transmission")
        }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Transmission", isDirectory: true)
    }

    static func scan(_ folder: URL, fallback: URL) throws -> Self {
        let fileManager = FileManager.default
        func files(in subfolder: String) throws -> [URL] {
            try fileManager.contentsOfDirectory(at: folder.appendingPathComponent(subfolder),
                                               includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        }

        let sources = try files(in: "Torrents")
        let resumes = (try? files(in: "Resume")) ?? []
        var resumeByHash: [String: URL] = [:]
        for file in resumes where file.pathExtension.lowercased() == "resume" {
            let stem = file.deletingPathExtension().lastPathComponent.lowercased()
            let key = stem.split(separator: ".").last.map(String.init) ?? stem
            if resumeByHash[key] == nil { resumeByHash[key] = file }
        }
        var entries: [Entry] = []
        var hashes = Set<String>()
        var skipped = 0
        for source in sources where ["magnet", "torrent"].contains(source.pathExtension.lowercased()) {
            guard source.pathExtension.lowercased() == "torrent",
                  let torrent = try? TorrentMetadata(file: source), torrent.finding == nil else {
                skipped += 1
                continue
            }
            guard hashes.insert(torrent.hash).inserted else { continue }
            var choices = [fallback]
            if let resume = resumeByHash[torrent.hash] ?? resumeByHash[String(torrent.hash.prefix(16))],
               let document = try? Bencode(file: resume),
               let destination = document.text(document.root["destination"]),
               destination.hasPrefix("/") {
                choices.insert(URL(fileURLWithPath: destination, isDirectory: true), at: 0)
            }
            let matched = choices.first { hasAllFiles(torrent, in: $0) }
            entries.append(Entry(source: source, torrent: torrent, folder: matched))
        }
        return Self(entries: entries.sorted { $0.torrent.name.localizedStandardCompare($1.torrent.name) == .orderedAscending },
                    skipped: skipped)
    }

    static func hasAllFiles(_ torrent: TorrentMetadata, in folder: URL) -> Bool {
        let root = folder.standardizedFileURL.resolvingSymlinksInPath()
        guard (try? root.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return false }
        return torrent.files.filter { $0.size > 0 }.allSatisfy { file in
            let url = root.appendingPathComponent(file.path).standardizedFileURL
            guard url.path == url.resolvingSymlinksInPath().path,
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, let size = values.fileSize else { return false }
            return Int64(size) == file.size
        }
    }
}

struct TransmissionImportSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var library = TransmissionLibrary.defaultLocation
    @State private var entries: [TransmissionLibrary.Entry] = []
    @State private var selected = Set<String>()
    @State private var skipped = 0
    @State private var scanning = true
    @State private var importing = false
    @State private var issue: String?
    @State private var importedCount: Int?
    @State private var failures: [String] = []
    @State private var revision = 0
    @State private var matching: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Import from Transmission", systemImage: "arrow.down.app")
                .font(.title2.bold())
            Text("Select completed downloads. Shoal verifies the local files and leaves each imported transfer paused.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Label(library.lastPathComponent, systemImage: "folder").help(library.path)
                Spacer()
                Button("Choose Transmission Folder…") {
                    if let folder = chooseFolder(startingAt: library) {
                        library = folder
                        revision += 1
                    }
                }
            }
            ZStack {
                if scanning {
                    HStack(spacing: 10) {
                        MetadataOrb().frame(width: 36, height: 36)
                        Text("Looking for downloads…").foregroundStyle(.secondary)
                    }
                } else if entries.isEmpty {
                    ContentUnavailableView("No importable torrents", systemImage: "tray",
                                           description: Text(issue ?? String(localized: "Choose the Transmission folder that contains its Torrents and Resume directories.")))
                } else {
                    List(entries) { entry in entryRow(entry) }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 225)
            .shoalAnimation(ShoalMotion.panel, value: scanning)
            if skipped > 0 {
                Text("\(skipped) items skipped. Shoal needs a readable .torrent file with a file list it can review.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let importedCount {
                Label("\(importedCount) transfers added for verification", systemImage: "checkmark.circle")
            }
            if !failures.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(failures, id: \.self) { Text($0) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 76)
                .foregroundStyle(.orange).font(.caption)
                .textSelection(.enabled)
            }
            HStack {
                Button(importedCount == nil ? "Cancel" : "Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Import Selected") { runImport() }
                    .shoalButton(prominent: true)
                    .disabled(scanning || selected.isEmpty || matching != nil)
            }
        }
        .padding(24).frame(width: 640)
        .disabled(importing).interactiveDismissDisabled(importing)
        .task(id: revision) { await scan() }
    }

    private func entryRow(_ entry: TransmissionLibrary.Entry) -> some View {
        HStack {
            Toggle(isOn: Binding(
                get: { selected.contains(entry.id) },
                set: { if $0 { selected.insert(entry.id) } else { selected.remove(entry.id) } }
            )) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.torrent.name).lineLimit(1).truncationMode(.middle)
                    Text(entry.folder?.path ?? String(localized: "Locate the downloaded files"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
            }
            .toggleStyle(.checkbox).disabled(entry.folder == nil)
            Spacer()
            if matching == entry.id {
                ProgressView().controlSize(.small)
            } else {
                Button(entry.folder == nil ? "Locate…" : "Change…") {
                    guard let picked = chooseFolder(startingAt: entry.folder ?? store.downloadFolder) else { return }
                    locate(entry, at: picked)
                }
                .disabled(matching != nil)
            }
        }
    }

    private func scan() async {
        scanning = true
        issue = nil
        importedCount = nil
        failures = []
        let root = library, fallback = store.downloadFolder
        let response = await Task.detached(priority: .userInitiated) {
            Result { try TransmissionLibrary.scan(root, fallback: fallback) }
        }.value
        guard !Task.isCancelled else { return }
        switch response {
        case .success(let result):
            entries = result.entries
            skipped = result.skipped
        case .failure(let error):
            entries = []
            skipped = 0
            issue = error.localizedDescription
        }
        selected = Set(entries.compactMap { $0.folder == nil ? nil : $0.id })
        scanning = false
    }

    private func chooseFolder(startingAt folder: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = folder
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func locate(_ entry: TransmissionLibrary.Entry, at picked: URL) {
        matching = entry.id
        Task {
            let matched = await Task.detached {
                [picked, picked.deletingLastPathComponent()].first { TransmissionLibrary.hasAllFiles(entry.torrent, in: $0) }
            }.value
            defer { matching = nil }
            guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
            if let matched {
                entries[index].folder = matched
                selected.insert(entry.id)
                failures = []
            } else {
                failures = [String(localized: "The selected folder does not contain all files at their original sizes.")]
            }
        }
    }

    private func runImport() {
        let batch = entries.filter { selected.contains($0.id) }
        importing = true
        failures = []
        Task {
            defer { importing = false }
            var added = Set<String>()
            var failed: [String] = []
            for entry in batch {
                guard let folder = entry.folder else { continue }
                do {
                    _ = try await store.engine.importExisting(entry.source, folder: folder)
                    added.insert(entry.id)
                } catch {
                    failed.append("\(entry.torrent.name) — \(error.localizedDescription)")
                }
            }
            entries.removeAll { added.contains($0.id) }
            selected.subtract(added)
            importedCount = (importedCount ?? 0) + added.count
            failures = failed
        }
    }
}
