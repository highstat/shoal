import SwiftUI

struct InspectorView: View {
    @Environment(Store.self) private var store

    var body: some View {
        if let t = store.transfer(store.selection) {
            TransferDetail(transfer: t)
                .id(t.id)
                .task(id: t.id) {
                    while !Task.isCancelled {
                        await store.refreshFiles(of: t.id)
                        try? await Task.sleep(for: .seconds(2))
                    }
                }
        } else {
            ContentUnavailableView("Nothing selected", systemImage: "sidebar.right", description: Text("Select a transfer to see its route, files and speed."))
        }
    }
}

private struct TransferDetail: View {
    @Environment(Store.self) private var store
    let transfer: Transfer
    @State private var confirmRemove = false
    @State private var confirmOverride = false

    var body: some View {
        let s = transfer.snap
        let kind = transfer.kind ?? .other
        let route = RouteState(s)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(s.name).font(.title3.weight(.bold)).textSelection(.enabled)
                    HStack(spacing: 6) {
                        LineBadge(kind: transfer.kind, size: 16)
                        Text(kind.title)
                        Text("·")
                        Text(URL(fileURLWithPath: s.savePath).lastPathComponent)
                    }
                    .foregroundStyle(.secondary)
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
                } else if !s.isDone {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Next station").font(.caption).foregroundStyle(.white.opacity(0.65))
                            Text(nextStation(route)).font(.headline).foregroundStyle(.white)
                        }
                        Spacer()
                        Text(s.paused ? String(localized: "Paused") : s.eta.map(Format.duration) ?? "—")
                            .font(.headline).foregroundStyle(.white)
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.88)))
                }

                StationList(snapshot: s, route: route, color: kind.color)

                section("Right now") {
                    row("Speed", "↓ \(Format.rate(s.downloadRate))   ↑ \(Format.rate(s.uploadRate))")
                    row("Connected to", String(localized: "\(s.peers) people (\(s.seeds) with the whole thing)"))
                    if s.swarmSeeds >= 0 { row("Sharing it overall", "\(max(s.swarmSeeds, 0) + max(s.swarmPeers, 0))") }
                    row("Downloaded", "\(Format.bytes(s.totalWantedDone)) of \(Format.bytes(s.totalWanted))")
                    row("Given back", Format.bytes(s.allTimeUpload))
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
                                        ProgressView(value: Double(f.done), total: Double(f.size)).controlSize(.mini)
                                    }
                                }
                            }
                            .toggleStyle(.checkbox)
                            .disabled(s.trust == .blocked)
                        }
                    }
                }

                section("Options") {
                    Toggle("Download in order, so you can watch while it downloads", isOn: Binding(get: { s.sequential }, set: { store.setSequential(transfer, $0) }))
                        .disabled(s.isDone || s.trust == .blocked)
                }

                HStack {
                    if !s.isDone && s.trust != .blocked {
                        Button(s.paused ? "Resume" : "Pause") { store.togglePause(transfer) }
                    }
                    Button("Open") { store.openMain(transfer) }.disabled(transfer.files.isEmpty || s.trust == .blocked)
                    Button("Show in Finder") { store.reveal(transfer) }
                }

                Divider().padding(.top, 8)
                HStack {
                    Group {
                        if s.state == .seeding { Text("Keeps sharing until you remove it") }
                        else { Text("Added \(s.addedTime.formatted(date: .abbreviated, time: .shortened))") }
                    }
                    .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Remove…", role: .destructive) { confirmRemove = true }
                }
            }
            .padding(20)
        }
        .confirmationDialog("Remove “\(s.name)”?", isPresented: $confirmRemove) {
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

    private func nextStation(_ r: RouteState) -> String {
        switch r.reached {
        case .added: String(localized: "Contents checked")
        case .checked: String(localized: "Connected")
        case .connected, .ready: String(localized: "Ready")
        }
    }

    @ViewBuilder
    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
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
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Station.allCases, id: \.self) { st in
                let passed = st.rawValue <= route.reached.rawValue
                let here = !route.done && !route.blocked && st == route.reached
                let last = st == .ready
                HStack(alignment: .top, spacing: 12) {
                    VStack(spacing: 0) {
                        ZStack {
                            if here {
                                Circle().fill(route.blocked ? .red : color).frame(width: 16, height: 16)
                            } else {
                                Circle().strokeBorder(passed ? (route.blocked ? .red : color) : .secondary, lineWidth: passed ? 2.5 : 1.5)
                                    .background(Circle().fill(Color(nsColor: .textBackgroundColor)))
                                    .frame(width: 12, height: 12)
                            }
                        }
                        .frame(width: 18, height: 18)
                        if !last {
                            Rectangle().fill(st.rawValue < route.reached.rawValue ? color : Color.secondary.opacity(0.35))
                                .frame(width: 3).frame(minHeight: 28)
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(st.title).fontWeight(passed ? .semibold : .regular).foregroundStyle(passed ? .primary : .secondary)
                        Text(detail(st)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.bottom, last ? 0 : 10)
                }
            }
        }
    }

    private func detail(_ st: Station) -> String {
        let s = snapshot
        switch st {
        case .added: return s.addedTime.formatted(date: .omitted, time: .shortened)
        case .checked:
            if s.trust == .pending { return String(localized: "Waiting for the file list") }
            if s.trust == .blocked { return String(localized: "Something looked wrong, stopped here") }
            if s.trust == .warning { return String(localized: "Allowed, with a warning") }
            return String(localized: "Names match, no disguised programs")
        case .connected where s.trust == .blocked, .ready where s.trust == .blocked:
            return String(localized: "Not reached")
        case .connected:
            return s.peers > 0 ? String(localized: "\(s.peers) people sharing it with you") : String(localized: "Looking for people sharing it")
        case .ready:
            if s.isDone { return s.completedTime.map { String(localized: "Finished at \($0.formatted(date: .omitted, time: .shortened))") } ?? String(localized: "Finished") }
            return String(localized: "\(Int(s.progress * 100))% downloaded")
        }
    }
}
