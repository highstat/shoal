import SwiftUI

struct InspectorView: View {
    @Environment(Store.self) private var store

    var body: some View {
        ZStack {
            if let transfer = store.transfer(store.selection) {
                TransferDetail(transfer: transfer)
                    .id(transfer.id)
                    .transition(.opacity)
            } else {
                ContentUnavailableView("Nothing selected", systemImage: "sidebar.right", description: Text("Select a transfer to see its route, files and speed."))
                    .transition(.opacity)
            }
        }
        .shoalAnimation(value: store.selection)
    }
}

private struct TransferDetail: View {
    @Environment(Store.self) private var store
    let transfer: Transfer
    @State private var confirmRemove = false
    @State private var confirmOverride = false
    @State private var reusing = false
    @State private var editingName = false
    @State private var newName = ""

    var body: some View {
        let s = transfer.snap
        let kind = transfer.kind ?? .other
        let route = RouteState(s)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top, spacing: 12) {
                    KindTile(kind: transfer.kind, tone: transfer.isOnTheMove ? ShoalPalette.ink : ShoalPalette.muted, size: 40)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(transfer.displayName).font(.title3.weight(.semibold)).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        if !transfer.alias.isEmpty {
                            Text(s.name).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Button("Rename…") { newName = transfer.alias; editingName = true }.controlSize(.small)
                        HStack(spacing: 5) {
                            Text(kind.title)
                            Text("·")
                            Text(URL(fileURLWithPath: s.savePath).lastPathComponent)
                            if s.totalWanted > 0 {
                                Text("·")
                                Text(Format.bytes(s.totalWanted)).monospacedDigit()
                            }
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                }

                if s.trust == .blocked {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Stopped at the contents check", systemImage: "exclamationmark.shield.fill").font(.headline).foregroundStyle(.red)
                        Text(Trust.sentence(s)).fixedSize(horizontal: false, vertical: true)
                        Button("Download Anyway…") { confirmOverride = true }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.08)))
                } else if let issue = transfer.issue {
                    TransferIssueView(transfer: transfer, issue: issue) { reusing = true }
                }

                if s.trust != .blocked, let video = transfer.video {
                    section("Playback") {
                        Picker("Video", selection: Binding(get: { video.id }, set: { id in
                            if let file = transfer.files.first(where: { $0.id == id }) { store.chooseVideo(file, in: transfer) }
                        })) {
                            ForEach(transfer.files.filter { $0.isVideo && $0.wanted }) { file in
                                Text(file.path.split(separator: "/").dropFirst().joined(separator: "/").nilIfEmpty ?? file.path).tag(file.id)
                            }
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        .disabled(transfer.nextChangePending)
                        if transfer.canWatch {
                            Label("Ready to watch", systemImage: "play.circle.fill")
                        } else if let buffer = transfer.bufferStatus {
                            Text(buffer).monospacedDigit()
                            ProgressView(value: Double(video.verifiedPrefix), total: Double(video.playbackBuffer))
                                .progressViewStyle(DotRailStyle(moving: transfer.isOnTheMove))
                                .accessibilityLabel(Text(buffer))
                        } else if !s.isDone && video.done < video.size && video.id != s.nextFile {
                            Button("Prepare for Playback") { store.chooseVideo(video, in: transfer) }
                        } else if video.verifiedPrefix >= video.playbackBuffer && video.done < video.size {
                            Text("Waiting for readable video data").font(.callout)
                        } else {
                            Text("Preparing video for playback").font(.callout)
                        }
                    }
                }

                section("Route") { StationList(snapshot: s, route: route) }

                let programs = transfer.files.filter { $0.wanted && VirusTotal.isProgram($0.path) }
                if !programs.isEmpty && s.trust != .blocked {
                    section("VirusTotal") { VirusTotalSection(transfer: transfer, programs: programs) }
                }

                if !transfer.files.isEmpty {
                    section("Files · \(transfer.files.filter(\.wanted).count) of \(transfer.files.count)") {
                        ForEach(transfer.files) { f in
                            Toggle(isOn: Binding(get: { f.wanted }, set: { store.setWanted(transfer, file: f, $0) })) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text((f.path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                                        Spacer()
                                        Text(Format.bytes(f.size)).foregroundStyle(.secondary).monospacedDigit()
                                    }
                                    if f.wanted && f.size > 0 && f.done < f.size {
                                        ProgressView(value: Double(f.done), total: Double(f.size))
                                            .progressViewStyle(DotRailStyle(moving: !s.paused && s.downloadRate > 0))
                                            .accessibilityLabel(Text(f.path))
                                    }
                                }
                            }
                            .toggleStyle(.checkbox)
                            .disabled(s.trust == .blocked)
                            .contextMenu {
                                if f.done == f.size, let url = store.fileURL(f, in: transfer) {
                                    Button("Check with VirusTotal") { VirusTotal.shared.check(url, force: true) }
                                        .disabled(!VirusTotal.shared.hasKey)
                                }
                            }
                            if f.wanted && f.done < f.size && s.trust != .blocked {
                                if s.nextFile == f.id {
                                    HStack {
                                        Label("Downloading next", systemImage: "arrow.up.to.line")
                                        Spacer()
                                        Button("Cancel priority") { store.prioritize(transfer, file: nil) }
                                    }.font(.caption)
                                } else {
                                    Button("Download Next") { store.prioritize(transfer, file: f.id) }
                                        .controlSize(.small).accessibilityLabel(Text("Download Next") + Text(", ") + Text(f.path))
                                }
                            }
                        }
                    }
                }

                Divider()
                DisclosureGroup("Diagnostics", isExpanded: Binding(
                    get: { store.diagnosticsFor == transfer.id },
                    set: { store.diagnosticsFor = $0 ? transfer.id : nil }
                )) {
                    row("Speed", "↓ \(Format.rate(s.downloadRate))   ↑ \(Format.rate(s.uploadRate))")
                    row("Connected to", String(localized: "Peers: \(s.peers) · Seeds: \(s.seeds)"))
                    if s.swarmSeeds >= 0 { row("Sharing it overall", "\(max(s.swarmSeeds, 0) + max(s.swarmPeers, 0))") }
                    row("Downloaded", "\(Format.bytes(s.totalWantedDone)) of \(Format.bytes(s.totalWanted))")
                    row("Given back", Format.bytes(s.allTimeUpload))
                }

                section("Options") {
                    Button("Use Existing Files…") { reusing = true }
                        .disabled(!s.hasMetadata || transfer.files.isEmpty || s.trust == .blocked)

                    Toggle("Download in order, so you can watch while it downloads", isOn: Binding(get: { s.sequential }, set: { store.setSequential(transfer, $0) }))
                        .disabled(s.isDone || s.trust == .blocked)
                }

                Divider()
                HStack {
                    Group {
                        if transfer.isSharing, SharingGoal.current.enabled { Text(goalText(s)) }
                        else if transfer.isSharing { Text("Sharing") }
                        else if s.isDone && s.paused { Text("Sharing paused") }
                        else { Text("Added \(s.addedTime.formatted(date: .abbreviated, time: .shortened))") }
                    }
                    .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Remove…", role: .destructive) { confirmRemove = true }
                }
            }
            .padding(20)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 8) {
                if transfer.canWatch {
                    Button { store.watch(transfer) } label: { Label("Watch", systemImage: "play.fill") }
                        .buttonStyle(ShoalButtonStyle(prominent: true))
                        .transition(.opacity)
                }
                if s.trust != .blocked {
                    Button(s.paused ? "Resume" : "Pause") { store.togglePause(transfer) }
                        .buttonStyle(ShoalButtonStyle())
                        .contentTransition(.opacity)
                        .shoalAnimation(value: s.paused)
                }
                Spacer(minLength: 0)
                Button { store.reveal(transfer) } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .labelStyle(.iconOnly)
                .help("Show in Finder")
                .buttonStyle(ShoalButtonStyle())
            }
            .controlSize(.large)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
            .shoalAnimation(value: transfer.canWatch)
            .shoalAnimation(value: s.isDone)
        }
        .alert("Transfer name", isPresented: $editingName) {
            TextField(s.name, text: $newName)
            Button("Save") { transfer.rename(newName) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Leave blank to use the original name.")
        }
        .sheet(isPresented: $reusing) { ExistingFilesSheet(transfer: transfer) }
        .confirmationDialog("Remove “\(transfer.displayName)”?", isPresented: $confirmRemove) {
            Button("Remove from List") { store.remove(transfer, deleteFiles: false) }
            Button("Remove and Delete Files", role: .destructive) { store.remove(transfer, deleteFiles: true) }
        } message: {
            Text("Removing from the list keeps the downloaded files.")
        }
        .confirmationDialog("Download “\(s.name)” anyway?", isPresented: $confirmOverride) {
            Button("Download Anyway", role: .destructive) { store.downloadAnyway(transfer) }
        } message: {
            Text("Shoal found something that often means malware. Only continue if you trust where this torrent came from.")
        }
    }

    private func goalText(_ s: TransferSnapshot) -> String {
        let goal = SharingGoal.current
        let ratio = SharingGoal.ratio(s).formatted(.number.precision(.fractionLength(2)))
        if goal.reached(s) { return String(localized: "Sharing goal reached · ratio \(ratio)") }
        if goal.ratio > 0 {
            let target = goal.ratio.formatted(.number.precision(.fractionLength(1)))
            return String(localized: "Shares until ratio \(target) · now \(ratio)")
        }
        return String(localized: "Shares for \(goal.days) days · ratio \(ratio)")
    }

    @ViewBuilder
    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider().padding(.bottom, 4)
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(ShoalPalette.ink)
            content()
        }
    }

    private func row(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit().multilineTextAlignment(.trailing)
        }
    }
}

/// The vertical list of stations, like the line map inside a metro car.
private struct StationList: View {
    let snapshot: TransferSnapshot
    let route: RouteState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Station.allCases, id: \.self) { st in
                let passed = st.rawValue < route.reached.rawValue || (route.done && st == .ready)
                let here = st == route.reached && !route.done
                let color: Color = route.blocked && st == route.reached ? .red : ShoalPalette.ink
                let last = st == .ready
                HStack(alignment: .top, spacing: 12) {
                    VStack(spacing: 0) {
                        ZStack {
                            if passed {
                                Circle().fill(color).frame(width: 14, height: 14)
                                Image(systemName: "checkmark").font(.system(size: 7, weight: .heavy)).foregroundStyle(ShoalPalette.onInk)
                            } else if here {
                                Circle().fill(color.opacity(0.18)).frame(width: 18, height: 18)
                                Circle().fill(color).frame(width: 8, height: 8)
                            } else {
                                Circle().strokeBorder(.secondary.opacity(0.45), lineWidth: 1.5).frame(width: 12, height: 12)
                            }
                        }
                        .frame(width: 18, height: 18)
                        if !last {
                            Capsule().fill(passed ? color.opacity(0.45) : ShoalPalette.border)
                                .frame(width: 2).frame(minHeight: 22)
                                .padding(.vertical, 3)
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(st.title).fontWeight(passed || here ? .medium : .regular).foregroundStyle(passed || here ? .primary : .secondary)
                        Text(detail(st)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.bottom, last ? 0 : 10)
                }
            }
        }
        .shoalAnimation(value: route)
    }

    private func detail(_ st: Station) -> String {
        let s = snapshot
        switch st {
        case .added: return s.addedTime.formatted(date: .omitted, time: .shortened)
        case .checked:
            if s.trust == .pending { return String(localized: "Waiting for the file list") }
            if s.trust == .blocked { return String(localized: "Something looked wrong, stopped here") }
            if s.trust == .warning { return String(localized: "Allowed, with a warning") }
            return String(localized: "No suspicious filenames found")
        case .connected where s.trust == .blocked, .ready where s.trust == .blocked:
            return String(localized: "Not reached")
        case .connected where s.isDone:
            return String(localized: "Everything received")
        case .connected:
            return s.peers > 0 ? String(localized: "Connected peers: \(s.peers)") : String(localized: "Looking for people sharing it")
        case .ready:
            if s.isDone { return s.completedTime.map { String(localized: "Finished at \($0.formatted(date: .omitted, time: .shortened))") } ?? String(localized: "Finished") }
            return String(localized: "\(Int(s.progress * 100))% downloaded")
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Programs, installers and archives in a transfer with their VirusTotal status.
private struct VirusTotalSection: View {
    @Environment(Store.self) private var store
    @Environment(\.openSettings) private var openSettings
    let transfer: Transfer
    let programs: [FileSnapshot]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !VirusTotal.shared.hasKey {
                HStack {
                    Text("Add your free VirusTotal API key to check the programs in this download.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Add Key…") { openSettings(.virusTotal) }.buttonStyle(ShoalButtonStyle()).controlSize(.small)
                }
            }
            ForEach(programs.prefix(8)) { f in
                if f.done == f.size, let url = store.fileURL(f, in: transfer) {
                    VTFileRow(file: url)
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "shield").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text((f.path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Text("Checked once it finishes downloading").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if programs.count > 8 {
                Text("\(programs.count - 8) more: use Check with VirusTotal on a file below.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
