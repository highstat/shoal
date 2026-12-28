// Privacy and laptop rules: VPN only, required encryption, an IP blocklist, and pausing or
// slowing down on battery, on a metered network and during calls.
//
// Rules pause the whole libtorrent session, so they never touch a transfer's own paused state:
// when a rule clears, everything continues exactly as the person left it.

import Foundation
import Observation

@MainActor @Observable
final class Rules {
    static let shared = Rules()

    enum Hold: Equatable {
        case vpnMissing, battery, expensive
    }

    /// The rule currently holding downloads, if any.
    private(set) var active: Hold?
    /// Download and upload are capped because the microphone is in use.
    private(set) var throttled = false
    /// The speed schedule's limits apply right now; `scheduleEnds` says until when.
    private(set) var scheduled = false
    private(set) var scheduleEnds: Date?
    private(set) var boundInterface: String?
    private(set) var blocklistRanges: Int?
    private(set) var blocklistStatus: String?
    private(set) var updatingBlocklist = false

    /// "Resume Anyway" for battery or metered network; dropped once that condition clears.
    @ObservationIgnored private var overridden: Hold?
    @ObservationIgnored private var engine: Engine?
    @ObservationIgnored private var sessionPaused = true
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var appliedRoute: String?
    @ObservationIgnored private var appliedLimits: (down: Int, up: Int)?
    @ObservationIgnored private var clock: Timer?

    /// Caps while a call is on: enough to keep downloading, little enough not to break the call.
    static let callDownload = 2 * 1024 * 1024
    static let callUpload = 64 * 1024

    private var defaults: UserDefaults { .standard }
    static var blocklistFile: URL { Store.stateDirectory.appendingPathComponent("blocklist.txt") }

    private init() {}

    /// Call right after the engine is created, before it starts, so a VPN-only session never
    /// opens a connection outside the VPN.
    func attach(_ engine: Engine) {
        self.engine = engine
        engine.setEncryption(required: defaults.bool(forKey: "requireEncryption"))
        Conditions.shared.onChange = { Rules.shared.evaluate() }
        Conditions.shared.start()
        // The schedule changes with the clock, not with any system event.
        clock = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { _ in
            MainActor.assumeIsolated { Rules.shared.evaluate() }
        }
        Task {
            await loadSavedBlocklist()
            ready = true
            evaluate()
        }
    }

    func evaluate() {
        guard let engine else { return }
        let conditions = Conditions.shared
        let vpnOnly = defaults.bool(forKey: "vpnOnly")

        let wanted = vpnOnly ? conditions.vpnInterface : nil
        if wanted != boundInterface { boundInterface = wanted }

        var hold: Hold?
        if vpnOnly && conditions.vpnInterface == nil { hold = .vpnMissing }
        else if defaults.bool(forKey: "pauseOnBattery") && conditions.onBattery { hold = .battery }
        else if defaults.bool(forKey: "pauseOnExpensive") && conditions.expensiveNetwork { hold = .expensive }
        if overridden != nil && overridden != hold { overridden = nil }
        let effective = hold == overridden ? nil : hold
        if effective != active { active = effective }

        let pause = effective != nil || !ready
        // Never fall back to wildcard listeners while waiting for the tunnel.
        let route = vpnOnly ? (wanted ?? "127.0.0.1") : ""
        if pause && !sessionPaused {
            engine.pauseAll(true)
            sessionPaused = true
        }
        if ready && appliedRoute != route {
            engine.bind(interface: route)
            appliedRoute = route
        }
        let calls = defaults.bool(forKey: "slowDuringCalls") && conditions.microphoneInUse
        if calls != throttled { throttled = calls }
        let window = Schedule.current.window(containing: Date())
        if (window != nil) != scheduled { scheduled = window != nil }
        if window?.end != scheduleEnds { scheduleEnds = window?.end }
        applyLimits()
        if !pause && sessionPaused {
            engine.pauseAll(false)
            sessionPaused = false
        }
    }

    func resumeAnyway() {
        guard let active, active != .vpnMissing else { return }
        overridden = active
        evaluate()
    }

    func setEncryption(required: Bool) {
        defaults.set(required, forKey: "requireEncryption")
        engine?.setEncryption(required: required)
    }

    /// Applies the person's limits, lowered while a call is on.
    func applyLimits() {
        let schedule = Schedule.current
        func bytes(_ kb: Int) -> Int { min(max(0, kb), Int(Int32.max) / 1024) * 1024 }
        let userDown = bytes(scheduled ? schedule.downloadKB : defaults.integer(forKey: "downloadLimitKB"))
        let userUp = bytes(scheduled ? schedule.uploadKB : defaults.integer(forKey: "uploadLimitKB"))
        func cap(_ user: Int, _ limit: Int) -> Int { user == 0 ? limit : min(user, limit) }
        let limits = throttled ? (down: cap(userDown, Self.callDownload), up: cap(userUp, Self.callUpload))
                               : (down: userDown, up: userUp)
        if appliedLimits?.down != limits.down || appliedLimits?.up != limits.up {
            engine?.setRateLimits(download: limits.down, upload: limits.up)
            appliedLimits = limits
        }
    }

    // MARK: blocklist

    func loadSavedBlocklist() async {
        guard FileManager.default.fileExists(atPath: Self.blocklistFile.path) else { return }
        blocklistRanges = await engine?.setIPFilter(Self.blocklistFile)
        if blocklistRanges == nil { blocklistStatus = String(localized: "The saved blocklist couldn't be read.") }
    }

    /// Downloads a P2P or eMule DAT list, plain or gzip-compressed, and applies it.
    func updateBlocklist(from source: URL) async {
        guard !updatingBlocklist else { return }
        updatingBlocklist = true
        blocklistStatus = nil
        defer { updatingBlocklist = false }
        do {
            var data: Data
            if source.isFileURL {
                data = try Data(contentsOf: source)
            } else {
                guard ["http", "https"].contains(source.scheme?.lowercased() ?? "") else {
                    throw EngineError(message: String(localized: "Use an http or https address."))
                }
                let (body, response) = try await URLSession.shared.data(from: source)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw EngineError(message: String(localized: "The server answered \(http.statusCode)."))
                }
                data = body
            }
            guard data.count < 200 * 1024 * 1024 else { throw EngineError(message: String(localized: "The list is too large.")) }
            if data.starts(with: [0x1f, 0x8b]) { data = try await Self.gunzip(data) }
            try FileManager.default.createDirectory(at: Self.blocklistFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let candidate = Store.stateDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: candidate) }
            try data.write(to: candidate)
            guard let ranges = await engine?.setIPFilter(candidate), ranges > 0 else {
                throw EngineError(message: String(localized: "No address ranges found. Use a P2P or eMule DAT list."))
            }
            do {
                try data.write(to: Self.blocklistFile, options: .atomic)
            } catch {
                _ = await engine?.setIPFilter(blocklistRanges == nil ? nil : Self.blocklistFile)
                throw error
            }
            blocklistRanges = ranges
            if !source.isFileURL { defaults.set(source.absoluteString, forKey: "blocklistURL") }
        } catch {
            blocklistStatus = error.localizedDescription
        }
    }

    func clearBlocklist() async {
        try? FileManager.default.removeItem(at: Self.blocklistFile)
        _ = await engine?.setIPFilter(nil)
        blocklistRanges = nil
        blocklistStatus = nil
    }

    private static func gunzip(_ data: Data) async throws -> Data {
        try await Task.detached {
            let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gz")
            try data.write(to: input)
            defer { try? FileManager.default.removeItem(at: input) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
            process.arguments = ["-dc", input.path]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw EngineError(message: String(localized: "The list couldn't be unpacked.")) }
            return output
        }.value
    }
}

/// Alternative speed limits for part of the day, on chosen weekdays. The window may cross midnight.
struct Schedule {
    var enabled: Bool
    var from: Int          // minutes after midnight
    var to: Int
    var days: Int          // bit 0 = Sunday ... bit 6 = Saturday
    var downloadKB: Int    // 0 = unlimited
    var uploadKB: Int

    static var current: Schedule {
        let d = UserDefaults.standard
        return Schedule(enabled: d.bool(forKey: "scheduleEnabled"),
                        from: d.object(forKey: "scheduleFrom") as? Int ?? 8 * 60,
                        to: d.object(forKey: "scheduleTo") as? Int ?? 23 * 60,
                        days: d.object(forKey: "scheduleDays") as? Int ?? 0b1111111,
                        downloadKB: d.object(forKey: "scheduleDownKB") as? Int ?? 1024,
                        uploadKB: d.object(forKey: "scheduleUpKB") as? Int ?? 128)
    }

    /// The active window around `date`, with its end, or nil when the normal limits apply.
    func window(containing date: Date, calendar: Calendar = .current) -> (start: Date, end: Date)? {
        guard enabled, from != to, days & 0b1111111 != 0 else { return nil }
        let midnight = calendar.startOfDay(for: date)
        // A window that crosses midnight belongs to the day it started, so look at yesterday too.
        for dayOffset in [0, -1] {
            guard let day = calendar.date(byAdding: .day, value: dayOffset, to: midnight) else { continue }
            let weekday = calendar.component(.weekday, from: day) - 1
            guard days & (1 << weekday) != 0,
                  let start = calendar.date(byAdding: .minute, value: from, to: day),
                  let end = calendar.date(byAdding: .minute, value: to > from ? to : to + 24 * 60, to: day) else { continue }
            if date >= start && date < end { return (start, end) }
        }
        return nil
    }
}

/// Stop sharing once a finished transfer has given back enough or shared long enough.
struct SharingGoal {
    var enabled: Bool
    var ratio: Double      // 0 = no ratio goal
    var days: Int          // 0 = no time goal
    var remove: Bool       // remove from the list (files stay) instead of pausing

    static var current: SharingGoal {
        let d = UserDefaults.standard
        return SharingGoal(enabled: d.bool(forKey: "goalEnabled"),
                           ratio: d.object(forKey: "goalRatio") as? Double ?? 1.0,
                           days: d.object(forKey: "goalDays") as? Int ?? 0,
                           remove: d.string(forKey: "goalAction") == "remove")
    }

    static func ratio(_ s: TransferSnapshot) -> Double {
        Double(s.allTimeUpload) / Double(max(1, s.totalWanted))
    }

    func reached(_ s: TransferSnapshot, now: Date = Date()) -> Bool {
        guard enabled, s.isDone else { return false }
        if ratio > 0 && Self.ratio(s) >= ratio { return true }
        if days > 0, let done = s.completedTime, now.timeIntervalSince(done) >= Double(days) * 86400 { return true }
        return false
    }
}
