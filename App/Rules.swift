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
    private(set) var boundInterface: String?
    private(set) var blocklistRanges: Int?
    private(set) var blocklistStatus: String?
    private(set) var updatingBlocklist = false

    /// "Resume Anyway" for battery or metered network; dropped once that condition clears.
    @ObservationIgnored private var overridden: Hold?
    @ObservationIgnored private var engine: Engine?
    @ObservationIgnored private var sessionPaused = false
    @ObservationIgnored private var appliedLimits: (down: Int, up: Int)?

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
        if defaults.bool(forKey: "vpnOnly") {
            engine.pauseAll(true)
            sessionPaused = true
            if let vpn = Conditions.findVPNInterface() {
                engine.bind(interface: vpn)
                boundInterface = vpn
            }
        }
        Conditions.shared.onChange = { Rules.shared.evaluate() }
        Conditions.shared.start()
        evaluate()
        Task { await loadSavedBlocklist() }
    }

    func evaluate() {
        guard let engine else { return }
        let conditions = Conditions.shared
        let vpnOnly = defaults.bool(forKey: "vpnOnly")

        let wanted = vpnOnly ? conditions.vpnInterface : nil
        if wanted != boundInterface {
            engine.bind(interface: wanted)
            boundInterface = wanted
        }

        var hold: Hold?
        if vpnOnly && conditions.vpnInterface == nil { hold = .vpnMissing }
        else if defaults.bool(forKey: "pauseOnBattery") && conditions.onBattery { hold = .battery }
        else if defaults.bool(forKey: "pauseOnExpensive") && conditions.expensiveNetwork { hold = .expensive }
        if overridden != nil && overridden != hold { overridden = nil }
        let effective = hold == overridden ? nil : hold
        if effective != active { active = effective }

        let pause = effective != nil
        if pause != sessionPaused {
            engine.pauseAll(pause)
            sessionPaused = pause
        }

        let calls = defaults.bool(forKey: "slowDuringCalls") && conditions.microphoneInUse
        if calls != throttled { throttled = calls }
        applyLimits()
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
        let userDown = defaults.integer(forKey: "downloadLimitKB") * 1024
        let userUp = defaults.integer(forKey: "uploadLimitKB") * 1024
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
            try data.write(to: Self.blocklistFile, options: .atomic)
            guard let ranges = await engine?.setIPFilter(Self.blocklistFile), ranges > 0 else {
                try? FileManager.default.removeItem(at: Self.blocklistFile)
                _ = await engine?.setIPFilter(nil)
                blocklistRanges = nil
                throw EngineError(message: String(localized: "No address ranges found. Use a P2P or eMule DAT list."))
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
