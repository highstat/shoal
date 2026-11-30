// Swift side of the engine: owns the libtorrent session on one serial queue and
// publishes immutable snapshots. Nothing here touches the main actor.

import Foundation

nonisolated enum TransferState: Int, Sendable {
    case checking = 0, metadata, downloading, finished, seeding
}

nonisolated enum TrustState: Int, Sendable {
    case pending = 0, ok, warning, blocked
}

nonisolated enum TrustReason: Int, Sendable {
    case none = 0, disguisedProgram, noVideo, archivedVideo, shortcut
}

nonisolated struct TransferSnapshot: Sendable, Equatable, Identifiable {
    var id: String
    var name: String
    var savePath: String
    var error: String
    var trustDetail: String
    var state: TransferState
    var trust: TrustState
    var reason: TrustReason
    var paused: Bool
    var hasMetadata: Bool
    var sequential: Bool
    var gated: Bool
    var progress: Double
    var totalWanted: Int64
    var totalWantedDone: Int64
    var totalSize: Int64
    var allTimeUpload: Int64
    var allTimeDownload: Int64
    var downloadRate: Int
    var uploadRate: Int
    var peers: Int
    var seeds: Int
    var swarmSeeds: Int
    var swarmPeers: Int
    var addedTime: Date
    var completedTime: Date?
    var queuePosition: Int

    /// Seconds to finish at the current rate, nil when unknown.
    var eta: TimeInterval? {
        guard downloadRate > 0, totalWanted > totalWantedDone else { return nil }
        return TimeInterval(totalWanted - totalWantedDone) / TimeInterval(downloadRate)
    }
    /// Finished downloading. A blocked torrent has nothing wanted, which libtorrent reports as "finished"; it is not done.
    var isDone: Bool { (state == .finished || state == .seeding) && trust != .blocked }
}

nonisolated struct FileSnapshot: Sendable, Equatable, Identifiable {
    var id: Int        // file index
    var path: String
    var size: Int64
    var done: Int64
    var priority: Int
    var wanted: Bool { priority > 0 }
}

nonisolated struct EngineError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

/// Reads a fixed-size C char array (imported as a tuple) as a String.
@inline(__always)
nonisolated private func string<T>(_ tuple: T) -> String {
    withUnsafeBytes(of: tuple) { raw in
        String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
    }
}

nonisolated extension TransferSnapshot {
    init(_ s: shoal_status) {
        id = string(s.id)
        name = string(s.name)
        savePath = string(s.save_path)
        error = string(s.error)
        trustDetail = string(s.trust_detail)
        state = TransferState(rawValue: Int(s.state)) ?? .checking
        trust = TrustState(rawValue: Int(s.trust)) ?? .pending
        reason = TrustReason(rawValue: Int(s.reason)) ?? .none
        paused = s.paused
        hasMetadata = s.has_metadata
        sequential = s.sequential
        gated = s.gated
        progress = Double(s.progress)
        totalWanted = s.total_wanted
        totalWantedDone = s.total_wanted_done
        totalSize = s.total_size
        allTimeUpload = s.all_time_upload
        allTimeDownload = s.all_time_download
        downloadRate = Int(s.download_rate)
        uploadRate = Int(s.upload_rate)
        peers = Int(s.num_peers)
        seeds = Int(s.num_seeds)
        swarmSeeds = Int(s.swarm_seeds)
        swarmPeers = Int(s.swarm_peers)
        addedTime = Date(timeIntervalSince1970: TimeInterval(s.added_time))
        completedTime = s.completed_time > 0 ? Date(timeIntervalSince1970: TimeInterval(s.completed_time)) : nil
        queuePosition = Int(s.queue_position)
    }
}

nonisolated final class Engine: @unchecked Sendable {
    // All mutable state below is touched only on `queue`.
    private let queue = DispatchQueue(label: "app.shoal.engine", qos: .utility)
    private var session: OpaquePointer?
    private var timer: DispatchSourceTimer?
    private var buffer: [shoal_status] = []

    init(stateDirectory: URL, port: Int = 51413) {
        let agent = "Shoal/0.1 libtorrent/\(String(cString: shoal_version()))"
        queue.sync {
            try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
            session = shoal_session_create(stateDirectory.path, Int32(port), agent)
        }
    }

    static var libtorrentVersion: String { String(cString: shoal_version()) }

    /// Calls `onUpdate` on the engine queue roughly every `interval` seconds with fresh snapshots.
    func start(interval: TimeInterval = 1, onUpdate: @escaping @Sendable ([TransferSnapshot]) -> Void) {
        queue.async { [self] in
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in
                guard let self, let snaps = self.pollAndList() else { return }
                onUpdate(snaps)
            }
            timer = t
            t.resume()
        }
    }

    private func pollAndList() -> [TransferSnapshot]? {
        guard let session else { return nil }
        shoal_poll(session)
        var count = Int(shoal_list(session, nil, 0))
        if buffer.count < count { buffer = Array(repeating: shoal_status(), count: max(count, 16)) }
        count = buffer.withUnsafeMutableBufferPointer { Int(shoal_list(session, $0.baseAddress, Int32($0.count))) }
        return buffer.prefix(min(count, buffer.count)).map(TransferSnapshot.init)
    }

    /// One synchronous poll, for tools and tests.
    func snapshot() -> [TransferSnapshot] { queue.sync { pollAndList() ?? [] } }

    private func perform<T: Sendable>(_ body: @escaping @Sendable (OpaquePointer) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async { [self] in
                guard let session else { return cont.resume(throwing: EngineError(message: "The engine is not running.")) }
                cont.resume(with: Result { try body(session) })
            }
        }
    }

    private func fire(_ body: @escaping @Sendable (OpaquePointer) -> Void) {
        queue.async { [self] in if let session { body(session) } }
    }

    @discardableResult
    func addMagnet(_ uri: String, saveTo folder: URL) async throws -> String {
        try await perform { s in
            var id = [CChar](repeating: 0, count: 65), err = [CChar](repeating: 0, count: 512)
            guard shoal_add_magnet(s, uri, folder.path, &id, &err, err.count) == 0 else {
                throw EngineError(message: String(decoding: err.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
            }
            return String(decoding: id.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    @discardableResult
    func addTorrentFile(_ file: URL, saveTo folder: URL) async throws -> String {
        try await perform { s in
            var id = [CChar](repeating: 0, count: 65), err = [CChar](repeating: 0, count: 512)
            guard shoal_add_torrent_file(s, file.path, folder.path, &id, &err, err.count) == 0 else {
                throw EngineError(message: String(decoding: err.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
            }
            return String(decoding: id.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    func files(of id: String) async -> [FileSnapshot] {
        (try? await perform { s -> [FileSnapshot] in
            let n = Int(shoal_files(s, id, nil, 0))
            guard n > 0 else { return [] }
            var out = [shoal_file](repeating: shoal_file(), count: n)
            let got = out.withUnsafeMutableBufferPointer { Int(shoal_files(s, id, $0.baseAddress, Int32(n))) }
            return out.prefix(min(got, n)).enumerated().map { i, f in
                FileSnapshot(id: i, path: string(f.path), size: f.size, done: f.done, priority: Int(f.priority))
            }
        }) ?? []
    }

    func pause(_ id: String) { fire { shoal_pause($0, id) } }
    func resume(_ id: String) { fire { shoal_resume($0, id) } }
    func remove(_ id: String, deleteFiles: Bool) { fire { shoal_remove($0, id, deleteFiles) } }
    func setFilePriority(_ id: String, file: Int, priority: Int) { fire { shoal_set_file_priority($0, id, Int32(file), Int32(priority)) } }
    func setSequential(_ id: String, _ on: Bool) { fire { shoal_set_sequential($0, id, on) } }
    func overrideTrust(_ id: String) { fire { shoal_override_trust($0, id) } }
    func setRateLimits(download: Int, upload: Int) { fire { shoal_set_rate_limits($0, Int32(download), Int32(upload)) } }
    func pauseAll(_ paused: Bool) { fire { shoal_pause_all($0, paused) } }

    /// Saves resume data and the session state, then frees the session. Blocks up to `timeout`.
    func shutdown(timeout: TimeInterval = 5) {
        queue.sync {
            timer?.cancel()
            timer = nil
            if let session { shoal_session_destroy(session, Int32(timeout * 1000)) }
            session = nil
        }
    }
}
