// shoal-cli: drives the engine without UI, for smoke tests.
//   shoal-cli <magnet-or-.torrent> [--dir PATH] [--seconds N] [--stop-after-mb N] [--cleanup] [--state PATH]
// Prints one status line per second. Exit code 0 when the torrent behaved, 1 on error.

import Foundation

var args = Array(CommandLine.arguments.dropFirst())
@MainActor func take(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    defer { args.removeSubrange(i...i + 1) }
    return args[i + 1]
}
let dir = URL(fileURLWithPath: take("--dir") ?? FileManager.default.temporaryDirectory.appendingPathComponent("shoal-cli").path)
let state = URL(fileURLWithPath: take("--state") ?? FileManager.default.temporaryDirectory.appendingPathComponent("shoal-cli-state").path)
let seconds = Int(take("--seconds") ?? "60") ?? 60
let stopMB = Int64(take("--stop-after-mb") ?? "0") ?? 0
guard seconds > 0 else { print("--seconds must be positive"); exit(2) }
let loopback = args.contains("--loopback")
args.removeAll { $0 == "--loopback" }
let benchmark = args.contains("--benchmark")
args.removeAll { $0 == "--benchmark" }
let cleanup = args.contains("--cleanup")
if args.contains("--list") {
    let engine = Engine(stateDirectory: state, port: 51500 + Int.random(in: 0..<300), loopback: loopback)
    if let message = engine.startupMessage { print(message); exit(1) }
    try? await Task.sleep(for: .seconds(3))
    for t in engine.snapshot() {
        print(String(format: "%@  %@  %.1f/%.1f MB  state=%d paused=%@ disk=%d", t.id, t.name, Double(t.totalWantedDone) / 1_048_576, Double(t.totalWanted) / 1_048_576, t.state.rawValue, t.paused ? "yes" : "no", t.diskIssue))
    }
    engine.shutdown()
    exit(0)
}
args.removeAll { $0 == "--cleanup" }
guard let source = args.first else {
    print("usage: shoal-cli <magnet-or-.torrent> [--dir PATH] [--seconds N] [--stop-after-mb N] [--cleanup]")
    exit(2)
}

try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
print("libtorrent \(Engine.libtorrentVersion) · saving to \(dir.path)")
let engine = Engine(stateDirectory: state, port: 51500 + Int.random(in: 0..<300), loopback: loopback)

if let message = engine.startupMessage { print(message); exit(1) }
print("tcp-first: \(engine.tcpFirst ? "on" : "off") · connections \(engine.limits.connections) · open files \(engine.limits.files)")

// Exercise the same metadata review and selected-files entry point as the app.
if benchmark {

    let clock = ContinuousClock()
    let start = clock.now
    do {
        let deadline = start.advanced(by: .seconds(seconds))
        try await engine.prepare(1, source: source, magnet: source.hasPrefix("magnet:"))
        var manifest = try await engine.manifest(1)
        while manifest.isEmpty && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
            manifest = try await engine.manifest(1)
        }
        let review = try await engine.reviewContents(1)
        guard review.trust == .ok else { throw EngineError(message: "This benchmark requires approved contents.") }
        let id = try await engine.startSelected(1, folder: dir, indices: Set(manifest.map(\.id)))
        while clock.now < deadline {
            if let t = engine.snapshot().first(where: { $0.id == id }) {
                if !t.error.isEmpty { throw EngineError(message: t.error) }
                if t.isDone && t.totalWantedDone == t.totalWanted {
                    for file in manifest {
                        let url = dir.appendingPathComponent(file.path)
                        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                        guard (attributes[.size] as? NSNumber)?.int64Value == file.size,
                              let stream = FileHandle(forReadingAtPath: url.path) else {
                            throw EngineError(message: "Incomplete file: " + file.path)
                        }
                        try stream.close()
                    }
                    let elapsed = start.duration(to: clock.now).components
                    let time = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                    print(String(format: "ready_seconds=%.6f bytes=%lld", time, t.totalWantedDone))
                    engine.shutdown()
                    exit(0)
                }
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw EngineError(message: "Timed out waiting for verified files.")
    } catch {
        print("Benchmark failed: \(error.localizedDescription)")
        engine.shutdown()
        exit(1)
    }
}

let id: String
do {
    if source.hasPrefix("magnet:") { id = try await engine.addMagnet(source, saveTo: dir) }
    else { id = try await engine.addTorrentFile(URL(fileURLWithPath: source), saveTo: dir) }
} catch {
    print("add failed: \(error.localizedDescription)")
    exit(1)
}
print("added \(id)")

var payloadWhileGated: Int64 = 0
var sawGated = false, sawMetadata = false, released = false
var last: TransferSnapshot?
for second in 1...seconds {
    try? await Task.sleep(for: .seconds(1))
    guard let t = engine.snapshot().first(where: { $0.id == id }) else { continue }
    last = t
    if t.gated { sawGated = true; payloadWhileGated = max(payloadWhileGated, t.totalWantedDone) }
    if t.hasMetadata { sawMetadata = true }
    if t.hasMetadata && !t.gated { released = true }
    let mb = Double(t.totalWantedDone) / 1_048_576
    print(String(format: "%3ds  state=%d trust=%d reason=%d gated=%@ meta=%@  %.1f/%.1f MB  ↓%.0f KB/s  peers=%d seeds=%d%@  %@",
                 second, t.state.rawValue, t.trust.rawValue, t.reason.rawValue, t.gated ? "yes" : "no", t.hasMetadata ? "yes" : "no",
                 mb, Double(t.totalWanted) / 1_048_576, Double(t.downloadRate) / 1024, t.peers, t.seeds, t.paused ? " paused" : (t.queued ? " queued" : ""),
                 t.error.isEmpty ? t.trustDetail : "error: \(t.error)"))
    if t.trust == .blocked { print("BLOCKED: \(t.reason) \(t.trustDetail)"); break }
    if t.isDone { print("DONE"); break }
    if stopMB > 0 && t.totalWantedDone >= stopMB * 1_048_576 { print("STOP: reached \(stopMB) MB"); break }
}

let files = await engine.files(of: id)
print("files: \(files.count)" + (files.first.map { " · first: \($0.path) (\($0.size) bytes, priority \($0.priority))" } ?? ""))
print("gate: sawGated=\(sawGated) payloadWhileGated=\(payloadWhileGated) metadata=\(sawMetadata) released=\(released)")
if cleanup {
    engine.remove(id, deleteFiles: true)
    try? await Task.sleep(for: .seconds(1.5))
    _ = engine.snapshot()
    print("removed and deleted data")
}
engine.shutdown()
exit(last == nil ? 1 : 0)
