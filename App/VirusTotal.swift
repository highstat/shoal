// VirusTotal checks for programs, installers and archives.
//
// Only a file's SHA-256 is sent for a lookup. A file is uploaded only when the person asks for
// it, after a warning that uploads are shared with VirusTotal's security community. The API key
// is the person's own and lives in the Keychain.
//
// A torrent stores piece hashes, not file hashes, so files are checked as each one finishes.

import AppKit
import CryptoKit
import Foundation
import Observation
import Security
import SwiftUI

// MARK: model

nonisolated struct VTVerdict: Codable, Equatable, Sendable {
    let sha256: String
    let malicious: Int
    let suspicious: Int
    let total: Int
    let label: String?
    let date: Date?
    /// When Shoal asked, for deciding when to ask again.
    var checked = Date()

    enum Level { case clean, caution, danger }
    /// A single engine's hit is often a false positive; three or more is a real signal.
    var level: Level {
        if malicious >= 3 { return .danger }
        if malicious > 0 || suspicious > 0 { return .caution }
        return .clean
    }
    var reportURL: URL { URL(string: "https://www.virustotal.com/gui/file/\(sha256)")! }
}

enum VTState: Equatable {
    case hashing, queued, checking
    case verdict(VTVerdict)
    case unknown(sha256: String)        // VirusTotal has never seen this file
    case uploading, analyzing
    case failed(String)
}

nonisolated struct VTError: LocalizedError, Sendable {
    enum Kind: Sendable { case rejectedKey, quota, unexpected, other }
    let message: String
    var kind: Kind = .other
    var errorDescription: String? { message }
}

// MARK: keychain

// Keychain operations can wait for a system dialog. Never run one during a SwiftUI render.
private actor Keychain {
    static let shared = Keychain()
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "app.shoal.Shoal",
         kSecAttrAccount as String: "virustotal"]
    }

    func exists() -> Bool {
        // An existence query does not request the secret.
        SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    func read() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else {
            let result = SecItemDelete(query as CFDictionary)
            return result == errSecSuccess || result == errSecItemNotFound
        }
        let data = [kSecValueData as String: Data(value.utf8)]
        let status = SecItemUpdate(query as CFDictionary, data as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}

// MARK: API client

/// Serialises requests and keeps to the free tier's four per minute.
actor VTClient {
    static let shared = VTClient()
    private let base = URL(string: "https://www.virustotal.com/api/v3/")!
    private var lastRequest = Date.distantPast
    static let spacing: TimeInterval = 15.5

    private func waitTurn() async throws {
        // Other requests can enter the actor while this one sleeps.
        while true {
            let wait = Self.spacing - Date().timeIntervalSince(lastRequest)
            if wait <= 0 { lastRequest = Date(); return }
            try await Task.sleep(for: .seconds(wait))
        }
    }

    private func request(_ path: String, key: String) -> URLRequest {
        var r = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 60)
        r.setValue(key, forHTTPHeaderField: "x-apikey")
        r.setValue("application/json", forHTTPHeaderField: "accept")
        return r
    }

    private func send(_ r: URLRequest) async throws -> (Int, [String: Any]) {
        try await waitTurn()
        let (data, response) = try await URLSession.shared.data(for: r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        try Self.raise(status, json)
        return (status, json)
    }

    private static func raise(_ status: Int, _ json: [String: Any]) throws {
        guard status >= 400, status != 404 else { return }
        let code = (json["error"] as? [String: Any])?["code"] as? String ?? ""
        switch (status, code) {
        case (401, _), (_, "WrongCredentialsError"):
            throw VTError(message: String(localized: "VirusTotal rejected the API key."), kind: .rejectedKey)
        case (429, _), (_, "QuotaExceededError"):
            throw VTError(message: String(localized: "VirusTotal's request limit was reached. Try again in a minute."), kind: .quota)
        default:
            throw VTError(message: String(localized: "VirusTotal answered \(status)."))
        }
    }

    /// nil when VirusTotal has never seen the file.
    func lookup(_ sha256: String, key: String) async throws -> VTVerdict? {
        let (status, json) = try await send(request("files/\(sha256)", key: key))
        if status == 404 { return nil }
        guard let attributes = (json["data"] as? [String: Any])?["attributes"] as? [String: Any],
              let stats = attributes["last_analysis_stats"] as? [String: Int] else {
            throw VTError(message: String(localized: "VirusTotal sent an unexpected answer."), kind: .unexpected)
        }
        // An empty analysis (still queued after an upload) has no engines yet.
        let total = stats.values.reduce(0, +) - (stats["type-unsupported"] ?? 0) - (stats["timeout"] ?? 0) - (stats["failure"] ?? 0)
        let label = (attributes["popular_threat_classification"] as? [String: Any])?["suggested_threat_label"] as? String
        let date = (attributes["last_analysis_date"] as? Double).map { Date(timeIntervalSince1970: $0) }
        return VTVerdict(sha256: sha256, malicious: stats["malicious"] ?? 0, suspicious: stats["suspicious"] ?? 0,
                         total: max(0, total), label: label, date: date)
    }

    /// Uploads a file (up to 650 MB) and returns the analysis id.
    func upload(_ file: URL, key: String) async throws -> String {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= 650 * 1024 * 1024 else { throw VTError(message: String(localized: "VirusTotal accepts files up to 650 MB.")) }
        var target = base.appendingPathComponent("files")
        if size > 32 * 1024 * 1024 {
            let (_, json) = try await send(request("files/upload_url", key: key))
            guard let link = json["data"] as? String, let url = URL(string: link) else {
                throw VTError(message: String(localized: "VirusTotal didn't provide an upload address."))
            }
            target = url
        }
        let boundary = "shoal-" + UUID().uuidString
        let body = try Self.multipart(file, boundary: boundary)
        defer { try? FileManager.default.removeItem(at: body) }
        var r = URLRequest(url: target, timeoutInterval: 600)
        r.httpMethod = "POST"
        r.setValue(key, forHTTPHeaderField: "x-apikey")
        r.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        try await waitTurn()
        let (data, response) = try await URLSession.shared.upload(for: r, fromFile: body)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        try Self.raise(status, json)
        guard let id = (json["data"] as? [String: Any])?["id"] as? String else {
            throw VTError(message: String(localized: "VirusTotal sent an unexpected answer."))
        }
        return id
    }

    /// True once the analysis has finished.
    func analysisDone(_ id: String, key: String) async throws -> Bool {
        let (_, json) = try await send(request("analyses/\(id)", key: key))
        let status = ((json["data"] as? [String: Any])?["attributes"] as? [String: Any])?["status"] as? String
        return status == "completed"
    }

    /// Writes the multipart body to a temporary file, streaming the payload in chunks.
    private static func multipart(_ file: URL, boundary: String) throws -> URL {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: out.path, contents: nil)
        let writer = try FileHandle(forWritingTo: out)
        defer { try? writer.close() }
        let name = file.lastPathComponent.replacingOccurrences(of: "\"", with: "")
        writer.write(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty { writer.write(chunk) }
        writer.write(Data("\r\n--\(boundary)--\r\n".utf8))
        return out
    }
}

// MARK: checks

@MainActor @Observable
final class VirusTotal {
    static let shared = VirusTotal()

    /// State per file path.
    private(set) var states: [String: VTState] = [:]
    private(set) var hasKey = false
    private(set) var keyHint: String?
    @ObservationIgnored private var keyRevision = 0
    /// VirusTotal turned the saved key down during a check; Settings asks for a new one.
    private(set) var keyRejected = false
    /// Progress of checking a key before it is saved.
    private(set) var keyCheck: KeyCheck = .idle

    enum KeyCheck: Equatable {
        case idle, checking
        case failed(String)
        /// VirusTotal couldn't be reached, so the key is unchecked; it can still be saved.
        case unreachable(String)
    }

    /// EICAR's test file: every key may look it up, and VirusTotal always knows it.
    nonisolated static let probeHash = "275a021bbfb6489e54d471899f7db9d1663fc695ec2fe2a2c4538aabf651fd0f"
    @ObservationIgnored private var cache: [String: VTVerdict] = [:]
    @ObservationIgnored private var hashes: [String: String] = [:]
    @ObservationIgnored private var running: Set<String> = []
    private static var cacheFile: URL { Store.stateDirectory.appendingPathComponent("virustotal.json") }
    /// Cached verdicts older than this are looked up again.
    static let freshFor: TimeInterval = 7 * 86400

    nonisolated static let programExtensions: Set<String> = [
        "dmg", "pkg", "mpkg", "exe", "msi", "bat", "cmd", "com", "scr", "ps1", "vbs", "jar", "apk", "ipa", "deb",
        "rpm", "appimage", "sh", "command", "zip", "rar", "7z", "tar", "gz", "tgz", "xz", "iso", "img", "dylib", "kext",
    ]

    /// Installers, programs, scripts and archives; a file inside an .app's MacOS folder counts too.
    nonisolated static func isProgram(_ path: String) -> Bool {
        let lower = path.lowercased()
        if lower.contains(".app/contents/macos/") { return true }
        return programExtensions.contains((lower as NSString).pathExtension)
    }

    private init() {
        Task {
            let saved = await Keychain.shared.exists()
            if keyRevision == 0 { hasKey = saved }
        }
        if let data = try? Data(contentsOf: Self.cacheFile),
           let saved = try? JSONDecoder().decode([String: VTVerdict].self, from: data) { cache = saved }
    }

    var autoCheck: Bool { (UserDefaults.standard.object(forKey: "virusTotalAuto") as? Bool ?? true) && hasKey }

    @discardableResult
    func setKey(_ key: String?) async -> Bool {
        keyCheck = .checking
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard await Keychain.shared.write(trimmed) else {
            keyCheck = .failed(String(localized: "Could not update the saved key in Keychain."))
            return false
        }
        keyRevision += 1
        hasKey = trimmed?.isEmpty == false
        keyHint = trimmed.map { "••••••••" + $0.suffix(4) }
        keyRejected = false
        keyCheck = .idle
        states = states.filter { if case .failed = $0.value { false } else { true } }
        return true
    }

    private func lookupKey() async throws -> String {
        let revision = keyRevision
        guard let key = await Keychain.shared.read(), revision == keyRevision else {
            throw VTError(message: String(localized: "Could not read the VirusTotal key. Check Keychain access in Settings."))
        }
        keyHint = "••••••••" + key.suffix(4)
        return key
    }

    /// VirusTotal keys are 64 hexadecimal characters.
    nonisolated static func plausibleKey(_ key: String) -> Bool {
        key.count == 64 && key.allSatisfy(\.isHexDigit)
    }

    func resetKeyCheck() { if keyCheck != .checking { keyCheck = .idle } }

    /// Tries the key with one lookup and saves it only if VirusTotal accepts it, so a typo shows
    /// up here rather than as failed checks later. Returns true when saved.
    @discardableResult
    func verifyAndSave(_ raw: String) async -> Bool {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.plausibleKey(key) else {
            keyCheck = .failed(String(localized: "A VirusTotal API key is 64 characters: digits and the letters a to f."))
            return false
        }
        guard keyCheck != .checking else { return false }
        keyCheck = .checking
        do {
            _ = try await VTClient.shared.lookup(Self.probeHash, key: key)
        } catch let error as VTError {
            switch error.kind {
            case .rejectedKey, .other:
                keyCheck = .failed(error.message)
                return false
            case .quota, .unexpected:
                break  // VirusTotal accepted the key and answered
            }
        } catch {
            keyCheck = .unreachable(String(localized: "Couldn't reach VirusTotal to check the key: \(error.localizedDescription)"))
            return false
        }
        return await setKey(key)
    }

    func state(for file: URL) -> VTState? { states[file.standardizedFileURL.path] }

    /// Automatic checks run once per file; a failure or an unknown file waits for a manual retry.
    func checkIfNew(_ file: URL) {
        guard states[file.standardizedFileURL.path] == nil else { return }
        check(file)
    }

    /// The worst verdict among files under a folder (a transfer's save path and name).
    func worst(under root: URL) -> (file: String, verdict: VTVerdict)? {
        let prefix = root.standardizedFileURL.path + "/"
        var worst: (String, VTVerdict)?
        for (path, state) in states where path.hasPrefix(prefix) || path == root.standardizedFileURL.path {
            guard case .verdict(let v) = state, v.level != .clean else { continue }
            if worst == nil || v.malicious > worst!.1.malicious { worst = ((path as NSString).lastPathComponent, v) }
        }
        return worst
    }

    /// Looks the file up by hash. With `force`, ignores the cached verdict.
    func check(_ file: URL, force: Bool = false) {
        let path = file.standardizedFileURL.path
        guard !running.contains(path) else { return }
        if !force, case .verdict = states[path] { return }
        running.insert(path)
        states[path] = .hashing
        Task {
            defer { running.remove(path) }
            do {
                let sha = try await hash(path)
                if !force, let cached = cache[sha], Date().timeIntervalSince(cached.checked) < Self.freshFor {
                    states[path] = .verdict(cached)
                    return
                }
                states[path] = .checking
                let key = try await lookupKey()
                if let verdict = try await VTClient.shared.lookup(sha, key: key), verdict.total > 0 {
                    remember(verdict)
                    states[path] = .verdict(verdict)
                } else {
                    states[path] = .unknown(sha256: sha)
                }
            } catch {
                if (error as? VTError)?.kind == .rejectedKey { keyRejected = true }
                states[path] = .failed(error.localizedDescription)
            }
        }
    }

    /// Uploads a file VirusTotal hasn't seen, waits for the analysis, then shows the verdict.
    func upload(_ file: URL) {
        let path = file.standardizedFileURL.path
        guard !running.contains(path), hasKey else { return }
        running.insert(path)
        states[path] = .uploading
        Task {
            defer { running.remove(path) }
            do {
                let key = try await lookupKey()
                let sha = try await hash(path)
                let analysis = try await VTClient.shared.upload(file, key: key)
                states[path] = .analyzing
                for _ in 0..<40 {
                    if try await VTClient.shared.analysisDone(analysis, key: key) { break }
                }
                if let verdict = try await VTClient.shared.lookup(sha, key: key), verdict.total > 0 {
                    remember(verdict)
                    states[path] = .verdict(verdict)
                } else {
                    states[path] = .failed(String(localized: "The analysis is taking long. Check again later."))
                }
            } catch {
                if (error as? VTError)?.kind == .rejectedKey { keyRejected = true }
                states[path] = .failed(error.localizedDescription)
            }
        }
    }

    private func remember(_ verdict: VTVerdict) {
        cache[verdict.sha256] = verdict
        try? FileManager.default.createDirectory(at: Self.cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(cache).write(to: Self.cacheFile, options: .atomic)
    }

    private func hash(_ path: String) async throws -> String {
        if let known = hashes[path] { return known }
        let sha = try await Task.detached(priority: .utility) { () throws -> String in
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
        hashes[path] = sha
        return sha
    }
}

// MARK: views

/// One file's VirusTotal status with the next useful action.
struct VTFileRow: View {
    let file: URL
    var showName = true
    @State private var confirmUpload = false

    var body: some View {
        let state = VirusTotal.shared.state(for: file)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            icon(state)
            VStack(alignment: .leading, spacing: 2) {
                if showName { Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle) }
                Text(summary(state)).font(.callout).foregroundStyle(color(state)).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            actions(state).buttonStyle(ShoalButtonStyle()).controlSize(.small)
        }
        .confirmationDialog("Upload “\(file.lastPathComponent)” to VirusTotal?", isPresented: $confirmUpload) {
            Button("Upload") { VirusTotal.shared.upload(file) }
        } message: {
            Text("VirusTotal shares uploaded files with security companies. Don't upload anything private.")
        }
    }

    @ViewBuilder
    private func icon(_ state: VTState?) -> some View {
        switch state {
        case .hashing, .queued, .checking, .uploading, .analyzing: BusySpinner().foregroundStyle(.secondary)
        case .verdict(let v):
            Image(systemName: v.level == .clean ? "checkmark.shield" : "exclamationmark.shield.fill")
                .foregroundStyle(v.level == .danger ? Color.red : (v.level == .caution ? Color.orange : ShoalPalette.ink))
        case .unknown: Image(systemName: "questionmark.diamond").foregroundStyle(.secondary)
        case .failed: Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
        case nil: Image(systemName: "shield").foregroundStyle(.secondary)
        }
    }

    private func summary(_ state: VTState?) -> String {
        switch state {
        case .hashing: return String(localized: "Calculating the file's fingerprint…")
        case .queued, .checking: return String(localized: "Asking VirusTotal…")
        case .uploading: return String(localized: "Uploading to VirusTotal…")
        case .analyzing: return String(localized: "VirusTotal is analyzing the file…")
        case .verdict(let v):
            if v.level == .clean { return String(localized: "Clean: no detections by \(v.total) antivirus engines") }
            let base = String(localized: "Flagged by \(v.malicious + v.suspicious) of \(v.total) antivirus engines")
            return v.label.map { base + " · " + $0 } ?? base
        case .unknown: return String(localized: "VirusTotal hasn't seen this file yet.")
        case .failed(let message): return message
        case nil: return String(localized: "Not checked")
        }
    }

    private func color(_ state: VTState?) -> Color {
        if case .verdict(let v) = state, v.level == .danger { return .red }
        if case .verdict(let v) = state, v.level == .caution { return .orange }
        return .secondary
    }

    @ViewBuilder
    private func actions(_ state: VTState?) -> some View {
        switch state {
        case .verdict(let v):
            Button("Report") { NSWorkspace.shared.open(v.reportURL) }
                .accessibilityLabel(Text("Open VirusTotal report for \(file.lastPathComponent)"))
        case .unknown:
            Button("Upload…") { confirmUpload = true }
        case .failed, nil:
            Button("Check") { VirusTotal.shared.check(file, force: true) }
                .disabled(!VirusTotal.shared.hasKey)
        default:
            EmptyView()
        }
    }
}

/// Checks any file on disk, from the File menu.
struct VTCheckSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings
    let file: URL

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("VirusTotal").font(.title2.weight(.semibold))
            VTFileRow(file: file).padding(12).shoalBox()
            HStack {
                if !VirusTotal.shared.hasKey || VirusTotal.shared.keyRejected {
                    Button("Add API Key…") { dismiss(); openSettings(.virusTotal) }.buttonStyle(ShoalButtonStyle())
                }
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(ShoalButtonStyle()).keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 520)
        .onAppear { VirusTotal.shared.check(file) }
        .onChange(of: VirusTotal.shared.hasKey) { _, has in if has { VirusTotal.shared.check(file, force: true) } }
    }
}
