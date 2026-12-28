import Foundation

struct ManifestNode: Identifiable {
    let id: String
    let name: String
    let size: Int64?
    let fileIndex: Int?
    let children: [Self]?

    var fileIndices: [Int] {
        if let fileIndex { return [fileIndex] }
        return children?.flatMap(\.fileIndices) ?? []
    }

    static func tree(_ files: [(index: Int, path: String, size: Int64)]) -> [Self] {
        var folders: [String: [Self]] = [:]
        for file in files {
            let url = file.path as NSString
            folders[url.deletingLastPathComponent, default: []].append(
                Self(id: file.path, name: url.lastPathComponent, size: file.size, fileIndex: file.index, children: nil)
            )
        }
        for folder in folders.keys.filter({ !$0.isEmpty }) {
            var path = folder
            while !path.isEmpty {
                if folders[path] == nil { folders[path] = [] }
                path = (path as NSString).deletingLastPathComponent
            }
        }
        for path in folders.keys.sorted(by: { $0.utf8.count > $1.utf8.count }) where !path.isEmpty {
            let name = path as NSString
            let children = folders.removeValue(forKey: path)?.sorted(by: isOrdered) ?? []
            folders[name.deletingLastPathComponent, default: []].append(
                Self(id: path, name: name.lastPathComponent, size: nil, fileIndex: nil, children: children)
            )
        }
        return (folders[""] ?? []).sorted(by: isOrdered)
    }

    private static func isOrdered(_ first: Self, _ second: Self) -> Bool {
        first.name.localizedStandardCompare(second.name) == .orderedAscending
    }
}
