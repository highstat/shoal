import AppKit
import SwiftUI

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
              let free = volume.volumeAvailableCapacityForImportantUsage ?? volume.volumeAvailableCapacity.map(Int64.init) else {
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
    @State private var budget: FolderBudget?
    @State private var failure: String?
    @State private var folderError: String?
    @State private var starting = false
    @State private var attempt = 0

    private var bytes: Int64 { files.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.size } }
    private var fits: Bool { budget.map { $0.needed(files, selected: selected) <= $0.free } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Choose files to download").font(.title2.bold())
            if let contents {
                Text(contents.name).font(.headline).lineLimit(2).truncationMode(.middle)
                if contents.trust == .blocked || contents.trust == .warning {
                    Label(Trust.sentence(contents.reason, detail: contents.detail), systemImage: "exclamationmark.shield")
                        .foregroundStyle(contents.trust == .blocked ? Color.red : .orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("\(files.count) files · \(Format.bytes(files.reduce(0) { $0 + $1.size }))")
                    .font(.callout).foregroundStyle(.secondary)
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
                        HStack {
                            MetadataOrb().frame(width: 44, height: 44)
                            Text("Waiting for the file list").foregroundStyle(.secondary)
                        }
                        .transition(.opacity)
                    }
                } else {
                    List(tree, children: \.children) { node in
                        if let id = node.fileIndex, let size = node.size {
                            Toggle(isOn: Binding(get: { selected.contains(id) }, set: { on in
                                if on { selected.insert(id) } else { selected.remove(id) }
                            })) {
                                HStack {
                                    Text(node.name).lineLimit(1).truncationMode(.middle).help(node.id)
                                    Spacer()
                                    Text(Format.bytes(size)).foregroundStyle(.secondary)
                                }
                            }.toggleStyle(.checkbox)
                        } else {
                            Label(node.name, systemImage: "folder")
                        }
                    }
                    .listStyle(.inset)
                    .transition(.opacity)
                }
            }
            .frame(height: 210)
            .frame(maxWidth: .infinity)
            .shoalAnimation(ShoalMotion.panel, value: files.isEmpty)
            .shoalAnimation(value: failure != nil)
            if !files.isEmpty {
                HStack {
                    Label(folder.path, systemImage: "folder").lineLimit(1).truncationMode(.middle).help(folder.path)
                    Spacer()
                    Button("Choose Folder…") { choose(existing: false) }
                }
                if let budget {
                    Text("Selected \(Format.bytes(bytes)) · \(Format.bytes(budget.free)) free")
                        .font(.callout)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .shoalAnimation(value: bytes)
                }
                Button("Use Existing Files…") { choose(existing: true) }
                if budget != nil, !fits {
                    Text("Select fewer files or choose another disk.").foregroundStyle(.red)
                }
                if let budget, !selected.isDisjoint(with: budget.allocated.keys) {
                    Text("Matching files will be checked by hash. Missing or damaged pieces will be downloaded.").foregroundStyle(.secondary)
                }
                if let folderError { Text(folderError).foregroundStyle(.red) }
            }
            if let failure, !files.isEmpty {
                Text(failure).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack(spacing: 10) {
                Spacer()
                Button("Cancel", role: .cancel) { store.finishReview(source.id) }.keyboardShortcut(.cancelAction)
                Button { Task { try? await start() } } label: {
                    HStack(spacing: 7) {
                        if starting { BusySpinner().transition(.opacity.combined(with: .scale(scale: 0.6))) }
                        Text(starting ? "Adding…" : "Download").contentTransition(.opacity)
                    }
                    .frame(minWidth: 92)
                    .shoalAnimation(ShoalMotion.press, value: starting)
                }
                .buttonStyle(ShoalButtonStyle(prominent: true, busy: starting))
                .keyboardShortcut(.defaultAction)
                .disabled(!fits || selected.isEmpty || starting)
            }
            .buttonStyle(ShoalButtonStyle())
            .padding(10)
            .shoalBox()
        }
        .padding(24).frame(width: 540)
        .disabled(starting).interactiveDismissDisabled()
        .task(id: attempt) { await load() }
        .task(id: BudgetKey(folder: folder, count: files.count)) { await inspectFolder() }
        .onDisappear { store.engine.cancelReview(source.id) }
    }

    private struct BudgetKey: Equatable { var folder: URL; var count: Int }

    private func load() async {
        failure = nil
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
                    tree = ManifestNode.tree(found.map { ($0.id, $0.path, $0.size) })
                    files = found
                    selected = Set(found.map(\.id))
                    return
                }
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
