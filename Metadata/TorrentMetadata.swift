import CryptoKit
import Foundation

nonisolated struct TorrentMetadata: Sendable {
    struct File: Sendable {
        let path: String
        let size: Int64
    }

    let name: String
    let hash: String
    let files: [File]
    let size: Int64

    init(file: URL) throws {
        let document = try Bencode(file: file)
        guard let info = document.root["info"], let range = document.infoRange,
              let title = document.text(info["name.utf-8"]) ?? document.text(info["name"]) else {
            throw MetadataError.malformed
        }
        try Self.validate(title)

        func entry(_ properties: BencodeValue, path: [String]) throws -> File? {
            let attributes = document.text(properties["attr"]) ?? ""
            if attributes.contains("p") { return nil }
            guard !attributes.contains("l") else { throw MetadataError.unsafePath }
            guard let size = properties["length"]?.number, size >= 0 else { throw MetadataError.malformed }
            for part in path { try Self.validate(part) }
            return File(path: path.joined(separator: "/"), size: size)
        }

        let result: [File]
        if let entries = info["files"]?.elements {
            result = try entries.compactMap { value in
                guard let parts = (value["path.utf-8"] ?? value["path"])?.elements, !parts.isEmpty else {
                    throw MetadataError.malformed
                }
                let path = try parts.map { part in
                    guard let text = document.text(part) else { throw MetadataError.unsupported }
                    return text
                }
                return try entry(value, path: [title] + path)
            }
        } else if info["length"] != nil {
            result = try entry(info, path: [title]).map { [$0] } ?? []
        } else if info["meta version"]?.number == 2, let tree = info["file tree"]?.fields {
            let singleFile = tree.count == 1 && tree[title]?[""] != nil
            func walk(_ nodes: [String: BencodeValue], parent: [String]) throws -> [File] {
                if let leaf = nodes[""] {
                    guard nodes.count == 1, !parent.isEmpty else { throw MetadataError.malformed }
                    return try entry(leaf, path: parent).map { [$0] } ?? []
                }
                return try nodes.keys.sorted().flatMap { component in
                    try Self.validate(component)
                    guard let children = nodes[component]?.fields else { throw MetadataError.malformed }
                    return try walk(children, parent: parent + [component])
                }
            }
            result = try walk(tree, parent: singleFile ? [] : [title])
        } else {
            throw MetadataError.unsupported
        }
        guard !result.isEmpty else { throw MetadataError.unsupported }
        var total: Int64 = 0
        for file in result {
            let (sum, overflow) = total.addingReportingOverflow(file.size)
            guard !overflow else { throw MetadataError.tooLarge }
            total = sum
        }
        let bytes = document.data[range]
        let digest = info["pieces"] == nil && info["meta version"]?.number == 2
            ? Array(SHA256.hash(data: bytes)) : Array(Insecure.SHA1.hash(data: bytes))
        hash = digest.map { String(format: "%02x", $0) }.joined()
        name = title
        files = result
        size = total
    }

    private static func validate(_ component: String) throws {
        guard !component.isEmpty, component != ".", component != "..", !component.contains("/"),
              !component.contains("\\"), !component.contains("\0") else { throw MetadataError.unsafePath }
    }

    var finding: String? {
        let video: Set<String> = ["mkv", "mp4", "avi", "mov", "m4v", "wmv", "webm", "ts", "m2ts", "mpg", "mpeg", "flv"]
        let audio: Set<String> = ["mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "alac", "ape"]
        let programs: Set<String> = ["exe", "scr", "bat", "cmd", "com", "pif", "msi", "vbs", "vbe", "js", "jse", "wsf", "ps1", "hta", "cpl",
            "command", "sh", "bash", "zsh", "scpt", "applescript", "pkg", "mpkg", "app", "workflow", "scptd"]
        let packages: Set<String> = ["app", "workflow", "scptd", "pkg", "mpkg"]
        let archives: Set<String> = ["rar", "zip", "7z", "tar", "gz"]
        let hints = ["1080p", "720p", "2160p", "4k", "x264", "x265", "h264", "h265", "hevc", "bluray", "blu-ray", "bdrip", "webrip", "web-dl", "hdtv", "dvdrip", "hdrip", "camrip", ".mkv", ".mp4", ".avi"]
        let name = name.lowercased()
        let namedVideo = hints.contains { name.contains($0) }
        var mediaBytes: Int64 = 0
        var hasVideo = false
        var program: String?, shortcut: String?, archive: String?
        for file in files {
            let original = file.path as NSString
            if original.pathExtension.lowercased() == "lnk" { shortcut = original.lastPathComponent }
            // Finder shows the first package name instead of its internal resources.
            let package = original.pathComponents.dropLast().first { packages.contains(($0 as NSString).pathExtension.lowercased()) }
            let path = (package ?? file.path) as NSString
            let ext = path.pathExtension.lowercased()
            if video.contains(ext) && file.size > 0 { hasVideo = true; mediaBytes += file.size }
            if audio.contains(ext) { mediaBytes += file.size }
            if programs.contains(ext) || ext == "dmg" {
                let inner = (path.deletingPathExtension as NSString).pathExtension.lowercased()
                if video.contains(inner) || audio.contains(inner) {
                    return String(localized: "“\(path.lastPathComponent)” looks like media but has a program extension.")
                }
                if program == nil && ext != "dmg" { program = path.lastPathComponent }
            }
            if archives.contains(ext), archive == nil { archive = path.lastPathComponent }
        }
        if (namedVideo || mediaBytes > size / 2), let program {
            return String(localized: "“\(program)” is a program in a torrent that looks like media.")
        }
        if let shortcut { return String(localized: "“\(shortcut)” is a Windows shortcut that may run a program.") }
        if namedVideo && !hasVideo {
            if let archive { return String(localized: "The apparent video is inside the archive “\(archive)”.") }
            return String(localized: "The torrent is named like a video, but no video appears in its file list.")
        }
        return nil
    }
}
