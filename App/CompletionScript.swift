// Runs the person's own script when a download finishes, for Plex refreshes, Telegram messages,
// unpacking and the like.
//
// Values go in as separate arguments and environment variables, never through a shell command
// line, so a torrent's name can't inject commands. Blocked torrents never reach this point.

import AppKit
import Foundation
import Observation

@MainActor @Observable
final class CompletionScript {
    static let shared = CompletionScript()

    /// "exit 0 · 12:04" or an error, for Settings.
    private(set) var lastResult: String?
    private(set) var running = 0

    nonisolated static var logFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Shoal/completion-script.log")
    }
    nonisolated static let timeout: TimeInterval = 10 * 60

    private init() {}

    var enabled: Bool { UserDefaults.standard.bool(forKey: "scriptEnabled") }
    var script: URL? {
        UserDefaults.standard.string(forKey: "scriptPath").flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
    }

    func run(for snap: TransferSnapshot, in folder: URL, kind: Kind?) {
        guard enabled, let script else { return }
        execute(script, values: Self.values(name: snap.name, folder: folder, hash: snap.id, size: snap.totalWanted, kind: kind))
    }

    /// Runs the script once with sample values so people can see what it receives.
    func test() {
        guard let script else { return }
        let folder = Store.shared.downloadFolder
        execute(script, values: Self.values(name: "Example.Show.S01E01.1080p", folder: folder,
                                            hash: String(repeating: "0", count: 40), size: 1_073_741_824, kind: .series))
    }

    private static func values(name: String, folder: URL, hash: String, size: Int64, kind: Kind?) -> (args: [String], env: [String: String]) {
        let path = folder.appendingPathComponent(name).path
        let kindName: String = switch kind {
        case .films: "films"
        case .series: "series"
        case .apps: "apps"
        case .music: "music"
        case .other, nil: "other"
        }
        return ([path, name, folder.path, hash],
                ["SHOAL_PATH": path, "SHOAL_NAME": name, "SHOAL_FOLDER": folder.path, "SHOAL_HASH": hash,
                 "SHOAL_SIZE": String(size), "SHOAL_KIND": kindName])
    }

    private func execute(_ script: URL, values: (args: [String], env: [String: String])) {
        running += 1
        let started = Date()
        Task {
            let result = await Task.detached(priority: .utility) { Self.launch(script, values: values) }.value
            running -= 1
            let time = started.formatted(date: .omitted, time: .shortened)
            lastResult = result.map { String(localized: "exit \($0) · \(time)") } ?? String(localized: "couldn't start · \(time)")
        }
    }

    /// Returns the exit status, or nil if the script couldn't start. Output goes to the log.
    nonisolated private static func launch(_ script: URL, values: (args: [String], env: [String: String])) -> Int32? {
        let process = Process()
        // Executables run directly; a plain text script without the executable bit runs with zsh.
        if FileManager.default.isExecutableFile(atPath: script.path) {
            process.executableURL = script
            process.arguments = values.args
        } else {
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = [script.path] + values.args
        }
        var env = ProcessInfo.processInfo.environment
        env.merge(values.env) { _, new in new }
        process.environment = env
        process.currentDirectoryURL = URL(fileURLWithPath: values.env["SHOAL_FOLDER"] ?? NSHomeDirectory())
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice

        let log = logFile
        try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        func append(_ text: String) {
            guard let handle = try? FileHandle(forWritingTo: log) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            handle.write(Data(text.utf8))
        }
        let stamp = Date().formatted(.iso8601)
        append("\n== \(stamp) \(script.path) \"\(values.env["SHOAL_NAME"] ?? "")\"\n")
        do {
            try process.run()
        } catch {
            append("could not start: \(error.localizedDescription)\n")
            return nil
        }
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        // Keep at most 1 MB of output per run in the log.
        let output = pipe.fileHandleForReading.readDataToEndOfFile().prefix(1 << 20)
        process.waitUntilExit()
        deadline.cancel()
        append(String(decoding: output, as: UTF8.self))
        append("== exit \(process.terminationStatus)\n")
        // Keep the log small: past 2 MB, start a fresh one.
        if let size = try? FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int, size > 2 << 20 {
            try? FileManager.default.removeItem(at: log)
        }
        return process.terminationStatus
    }
}
