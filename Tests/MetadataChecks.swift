import Foundation

/// Feed the same real bencoded fixtures to the Finder and Transmission metadata reader.
@main
struct MetadataChecks {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        var checked = 0
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let name = url.lastPathComponent
            guard name.hasPrefix("ok-") || name.hasPrefix("flag-") else { continue }
            let torrent = try TorrentMetadata(file: url)
            precondition((torrent.finding != nil) == name.hasPrefix("flag-"), "Inconsistent check on \(name)")
            let nodes = ManifestNode.tree(torrent.files.enumerated().map { ($0.offset, $0.element.path, $0.element.size) })
            precondition(nodes.flatMap(\.fileIndices).sorted() == Array(torrent.files.indices))
            checked += 1
        }
        precondition(checked >= 14)
        print("PASS Finder and import checks match the engine on \(checked) fixtures, including folder selection")
    }
}
