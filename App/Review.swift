import AppKit
import SwiftUI

nonisolated extension URLResourceValues {
    // Some mounted volumes return zero for the important-usage estimate
    // despite reporting allocatable space through the standard capacity key.
    var shoalAvailableBytes: Int64? {
        if let estimate = volumeAvailableCapacityForImportantUsage, estimate > 0 { return estimate }
        return volumeAvailableCapacity.map(Int64.init) ?? volumeAvailableCapacityForImportantUsage
    }
}

struct ReviewSource: Identifiable {
    let id = UInt64.random(in: 1 ... .max)
    let source: String
    let file: URL?
}

/// Inspect the selected volume without changing its files. Credit disk blocks already
/// allocated to matching paths; libtorrent verifies their contents after confirmation.
nonisolated struct FolderBudget: Sendable {
    var free: Int64
    var allocated: [Int: Int64] = [:]

    static func read(_ folder: URL, files: [FileSnapshot]) throws -> Self {
        let root = folder.standardizedFileURL.resolvingSymlinksInPath()
        let volume = try root.resourceValues(forKeys: [.isDirectoryKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        guard volume.isDirectory == true, FileManager.default.isWritableFile(atPath: root.path),
              let free = volume.shoalAvailableBytes else {
            throw EngineError(message: String(localized: "Choose a writable folder on an available disk."))
        }
        var result = Self(free: free)
        for file in files {
            let url = root.appendingPathComponent(file.path).standardizedFileURL
            guard url.path.hasPrefix(root.path == "/" ? "/" : root.path + "/"), url.path == url.resolvingSymlinksInPath().path else {
                throw EngineError(message: String(localized: "A file points outside its download location. Choose another folder."))
            }
            if FileManager.default.fileExists(atPath: url.path) {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileAllocatedSizeKey, .fileSizeKey])
                guard values.isRegularFile == true, FileManager.default.isWritableFile(atPath: url.path) else {
                    throw EngineError(message: String(localized: "A matching path is not a writable file. Choose another folder."))
                }
                result.allocated[file.id] = min(file.size, Int64(values.fileSize ?? 0), Int64(values.fileAllocatedSize ?? 0))
            }
        }
        return result
    }

    func needed(_ files: [FileSnapshot], selected: Set<Int>) -> Int64 {
        files.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.size - (allocated[$1.id] ?? 0) }
    }
}

struct ReviewSheet: View {
    @Environment(Store.self) private var store
    let source: ReviewSource
    @State var folder: URL
    @State private var files: [FileSnapshot] = []
    @State private var tree: [ManifestNode] = []
    @State private var contents: ReviewContents?
    @State private var selected: Set<Int> = []
    @State private var query = ""
    @State private var waiting = false
    @State private var budget: FolderBudget?
    @State private var failure: String?
    @State private var folderError: String?
    @State private var starting = false
    @State private var attempt = 0

    private var bytes: Int64 { files.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.size } }
    private var fits: Bool { budget.map { $0.needed(files, selected: selected) <= $0.free } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Choose files to download").font(.title2.bold()).lineLimit(1)
                Spacer()
                if store.drafts.count > 1 {
                    Text("\(store.drafts.count) remaining").font(.callout).foregroundStyle(.secondary)
                }
            }
            if let contents {
                Text(contents.name).font(.headline).lineLimit(2).truncationMode(.middle)
                if contents.trust == .blocked || contents.trust == .warning {
                    let tone = contents.trust == .blocked ? Color.red : .orange
                    Label(Trust.sentence(contents.reason, detail: contents.detail), systemImage: "exclamationmark.shield.fill")
                        .foregroundStyle(tone)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(tone.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let matches = search.isEmpty ? files : files.filter { $0.path.localizedStandardContains(search) }
            if files.count > 1 {
                HStack(spacing: 10) {
                    TextField("Filter files", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("filter-files")
                        .overlay(alignment: .trailing) {
                            if !query.isEmpty {
                                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary).padding(.trailing, 5)
                                    .accessibilityLabel("Clear filter")
                            }
                        }
                    if !search.isEmpty {
                        Button("Only Matches") { selected = Set(matches.map(\.id)) }
                            .disabled(matches.isEmpty)
                            .help("Keep only files matching this filter. Other files will be unchecked.")
                            .accessibilityIdentifier("only-matches")
                    }
                    Button(search.isEmpty ? "Select All" : "Select Matches") { selected.formUnion(matches.map(\.id)) }
                        .disabled(matches.isEmpty)
                    Button(search.isEmpty ? "Select None" : "Deselect Matches") { selected.subtract(matches.map(\.id)) }
                        .disabled(matches.isEmpty)
                }
                .controlSize(.small).buttonStyle(ShoalButtonStyle())
            }
            ZStack {
                if files.isEmpty {
                    if let failure {
                        VStack(spacing: 10) {
                            Text(failure).multilineTextAlignment(.center).textSelection(.enabled)
                            Button("Retry") { attempt += 1 }
                        }
                        .transition(.opacity)
                    } else {
                        VStack(spacing: 12) {
                            MetadataOrb().frame(width: 48, height: 48)
                            if Rules.shared.active == .vpnMissing {
                                Text("Connect to a VPN to load the file list.")
                            } else if Rules.shared.active != nil {
                                Text("Waiting for downloads to resume")
                                Button("Resume Anyway") { Rules.shared.resumeAnyway() }
                            } else {
                                Text("Waiting for the file list").foregroundStyle(.secondary)
                                if waiting {
                                    Text("No file list yet. A peer with the metadata needs to be online.")
                                        .foregroundStyle(.secondary)
                                    Button("Retry") { attempt += 1 }
                                }
                            }
                        }
                        .transition(.opacity)
                    }
                } else if !search.isEmpty {
                    if matches.isEmpty {
                        ContentUnavailableView.search(text: search)
                    } else {
                        List(matches) { file in
                            fileRow(index: file.id, name: file.path, path: file.path, size: file.size)
                        }
                        .listStyle(.inset)
                    }
                } else {
                    List(tree, children: \.children) { node in
                        if let id = node.fileIndex, let size = node.size {
                            fileRow(index: id, name: node.name, path: node.id, size: size)
                        } else {
                            let members = node.fileIndices
                            let count = members.lazy.filter { selected.contains($0) }.count
                            HStack {
                                Button {
                                    if count == members.count { selected.subtract(members) }
                                    else { selected.formUnion(members) }
                                } label: {
                                    Image(systemName: count == members.count ? "checkmark.square.fill" : (count == 0 ? "square" : "minus.square.fill"))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text(node.name))
                                .accessibilityValue(Text("\(count) of \(members.count) selected"))
                                Label(node.name, systemImage: "folder").lineLimit(1)
                                Spacer()
                                Text("\(count)/\(members.count)").monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listStyle(.inset)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 208)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ShoalPalette.border).allowsHitTesting(false))
            .shoalAnimation(ShoalMotion.panel, value: files.isEmpty)
            .shoalAnimation(value: failure != nil)
            if !files.isEmpty {
                HStack {
                    Label((folder.path as NSString).abbreviatingWithTildeInPath, systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle).help(folder.path)
                    Spacer()
                    Button("Use Existing Files…") { choose(existing: true) }
                    Button("Choose Folder…") { choose(existing: false) }
                }
                if let budget {
                    HStack(spacing: 6) {
                        Text("\(selected.count) of \(files.count) selected")
                        Text("·").foregroundStyle(.secondary)
                        Text(Format.bytes(bytes)).fontWeight(.medium)
                        if !search.isEmpty {
                            let hidden = selected.count - matches.lazy.filter { selected.contains($0.id) }.count
                            if hidden > 0 {
                                Text("Selected outside filter: \(hidden)").foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Text("\(Format.bytes(budget.free)) free").foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .shoalAnimation(value: bytes)
                }
                if budget != nil, !fits {
                    Text("Select fewer files or choose another disk.").foregroundStyle(.red)
                }
                if contents?.trust != .blocked, let budget, !selected.isDisjoint(with: budget.allocated.keys) {
                    Text("Matching files will be checked by hash. Missing or damaged pieces will be downloaded.").foregroundStyle(.secondary)
                }
                if let folderError { Text(folderError).foregroundStyle(.red) }
            }
            if let failure, !files.isEmpty {
                Text(failure).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack(spacing: 10) {
                if store.drafts.count > 1 {
                    Button("Cancel All") { store.cancelReviews() }
                }
                Spacer()
                Button("Cancel", role: .cancel) { store.finishReview(source.id) }.keyboardShortcut(.cancelAction)
                Button { Task { try? await start() } } label: {
                    HStack(spacing: 7) {
                        if starting { BusySpinner().transition(.opacity.combined(with: .scale(scale: 0.6))) }
                        Text(starting ? "Adding…" : (contents?.trust == .blocked ? "Add Paused" : "Download")).contentTransition(.opacity)
                    }
                    .frame(minWidth: 92)
                    .shoalAnimation(ShoalMotion.press, value: starting)
                }
                .buttonStyle(ShoalButtonStyle(prominent: true, busy: starting))
                .keyboardShortcut(.defaultAction)
                .disabled(!fits || selected.isEmpty || starting)
            }
            .buttonStyle(ShoalButtonStyle())
            .padding(.top, 4)
        }
        .padding(24).frame(width: 600)
        .disabled(starting).interactiveDismissDisabled()
        .task(id: attempt) { await load() }
        .task(id: BudgetKey(folder: folder, count: files.count)) { await inspectFolder() }
        .onDisappear { store.engine.cancelReview(source.id) }
    }

    private func fileRow(index: Int, name: String, path: String, size: Int64) -> some View {
        Toggle(isOn: Binding(get: { selected.contains(index) }, set: { on in
            if on { selected.insert(index) } else { selected.remove(index) }
        })) {
            HStack {
                Text(name).lineLimit(1).truncationMode(.middle).help(path)
                Spacer()
                Text(Format.bytes(size)).foregroundStyle(.secondary).monospacedDigit()
            }
        }.toggleStyle(.checkbox)
    }

    private struct BudgetKey: Equatable { var folder: URL; var count: Int }

    private func load() async {
        failure = nil
        waiting = false
        let started = ContinuousClock.now
        let scoped = source.file?.startAccessingSecurityScopedResource() == true
        defer { if scoped { source.file?.stopAccessingSecurityScopedResource() } }
        do {
            try await store.engine.prepare(source.id, source: source.source, magnet: source.file == nil)
            while !Task.isCancelled {
                let found = try await store.engine.manifest(source.id)
                try Task.checkCancellation()
                if !found.isEmpty {
                    let summary = try await store.engine.reviewContents(source.id)
                    try Task.checkCancellation()
                    contents = summary
                    let roots = ManifestNode.tree(found.map { ($0.id, $0.path, $0.size) })
                    tree = roots.count == 1 ? (roots[0].children ?? roots) : roots
                    files = found
                    selected = Set(found.map(\.id))
                    return
                }
                if started.duration(to: .now) > .seconds(20) { waiting = true }
                try await Task.sleep(for: .milliseconds(500))
            }
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }

    private func choose(existing: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = folder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let prefix = url.lastPathComponent + "/"
        folder = existing && files.allSatisfy { $0.path.hasPrefix(prefix) } ? url.deletingLastPathComponent() : url
    }

    private func inspectFolder() async {
        budget = nil; folderError = nil
        guard !files.isEmpty else { return }
        do {
            let value = try await Task.detached { [folder, files] in try FolderBudget.read(folder, files: files) }.value
            if !Task.isCancelled { budget = value }
        } catch { if !Task.isCancelled { folderError = error.localizedDescription } }
    }

    private func start() async throws {
        try Task.checkCancellation()
        guard !starting else { throw CancellationError() }
        starting = true
        failure = nil
        defer { starting = false }
        await inspectFolder()
        do {
            guard fits else { throw EngineError(message: folderError ?? String(localized: "Select fewer files or choose another disk.")) }
            let id = try await store.engine.startSelected(source.id, folder: folder, indices: selected)
            store.finishReview(source.id, added: id)
        } catch {
            failure = error.localizedDescription
            throw error
        }
    }

}

struct ExistingFilesSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    let transfer: Transfer
    @State private var folder: URL?
    @State private var error: String?
    @State private var checking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Use Existing Files…").font(.title2.bold())
            Text(transfer.displayName).font(.headline)
            Text("Choose the folder containing this download. Matching pieces are kept. Missing or damaged pieces will be downloaded there.")
            Button("Choose Folder…") {
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                guard panel.runModal() == .OK, let url = panel.url else { return }
                folder = transfer.files.allSatisfy { $0.path.hasPrefix(url.lastPathComponent + "/") } ? url.deletingLastPathComponent() : url
                error = nil
            }
            if let folder { Text(folder.path).foregroundStyle(.secondary).textSelection(.enabled) }
            if let error { Text(error).foregroundStyle(.red) }
            Divider()
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Verify Files") { verify() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(folder == nil)
                    .shoalButton(prominent: true)
            }
        }.padding(22).frame(width: 460).disabled(checking)
    }

    private func verify() {
        guard let folder, !checking else { return }
        checking = true
        Task {
            defer { checking = false }
            do {
                let files = transfer.files
                let budget = try await Task.detached { try FolderBudget.read(folder, files: files) }.value
                let selected = Set(files.filter(\.wanted).map(\.id))
                guard !selected.isDisjoint(with: budget.allocated.keys) else {
                    throw EngineError(message: String(localized: "No matching files in this folder."))
                }
                guard budget.needed(files, selected: selected) <= budget.free else {
                    throw EngineError(message: String(localized: "Select fewer files or choose another disk."))
                }
                try await store.engine.recheck(transfer.id, folder: folder)
                transfer.playable = nil
                transfer.lastFileUpdate = .distantPast
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// A small arc that spins while work is in flight; still under Reduce Motion.
struct BusySpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var turning = false
    var body: some View {
        Circle()
            .trim(from: 0.12, to: 0.82)
            .stroke(style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            .frame(width: 11, height: 11)
            .rotationEffect(.degrees(turning ? 360 : 0))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) { turning = true }
            }
            .accessibilityHidden(true)
    }
}
