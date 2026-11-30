import Foundation

nonisolated enum MetadataError: LocalizedError {
    case malformed, tooLarge, unsafePath, unsupported

    var errorDescription: String? {
        switch self {
        case .malformed: String(localized: "The torrent metadata is invalid.")
        case .tooLarge: String(localized: "The metadata is too large to preview.")
        case .unsafePath: String(localized: "The torrent contains a symbolic link or an unsafe path.")
        case .unsupported: String(localized: "This torrent layout is not supported.")
        }
    }
}

nonisolated indirect enum BencodeValue {
    case bytes(Range<Int>)
    case integer(Int64)
    case list([BencodeValue])
    case dictionary([Data: BencodeValue])

    subscript(key: String) -> Self? {
        if case .dictionary(let dict) = self { dict[Data(key.utf8)] } else { nil }
    }
    var fields: [String: Self]? {
        guard case .dictionary(let dict) = self else { return nil }
        var result: [String: Self] = [:]
        for (key, value) in dict {
            guard let key = String(data: key, encoding: .utf8), result[key] == nil else { return nil }
            result[key] = value
        }
        return result
    }
    var elements: [Self]? { if case .list(let list) = self { list } else { nil } }
    var number: Int64? { if case .integer(let number) = self { number } else { nil } }
}

nonisolated struct Bencode {
    let data: Data
    let root: BencodeValue
    let infoRange: Range<Int>?

    init(file: URL) throws {
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw MetadataError.malformed
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let limit = 32 * 1024 * 1024
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw MetadataError.tooLarge }
        var parser = Parser(data: data)
        root = try parser.value(depth: 0)
        guard parser.offset == data.count else { throw MetadataError.malformed }
        self.data = data
        infoRange = parser.infoRange
    }

    func text(_ value: BencodeValue?) -> String? {
        guard case .bytes(let range) = value else { return nil }
        return String(bytes: data[range], encoding: .utf8)
    }

    private struct Parser {
        let data: Data
        var offset = 0
        var remaining = 250_000
        var infoRange: Range<Int>?

        var current: UInt8? { offset < data.count ? data[offset] : nil }

        mutating func value(depth: Int) throws -> BencodeValue {
            guard depth <= 48, remaining > 0 else { throw MetadataError.tooLarge }
            remaining -= 1
            switch current {
            case 100: // d
                offset += 1
                var fields: [Data: BencodeValue] = [:]
                while current != 101 {
                    let key = Data(data[try bytes()])
                    guard fields[key] == nil else { throw MetadataError.malformed }
                    let start = offset
                    fields[key] = try value(depth: depth + 1)
                    if depth == 0 && key == Data("info".utf8) { infoRange = start..<offset }
                }
                offset += 1
                return .dictionary(fields)
            case 108: // l
                offset += 1
                var elements: [BencodeValue] = []
                while current != 101 { elements.append(try value(depth: depth + 1)) }
                offset += 1
                return .list(elements)
            case 105: // i
                offset += 1
                let start = offset
                if current == 45 { offset += 1 }
                try digits(endingWith: 101)
                let raw = data[start..<(offset - 1)]
                guard let number = Int64(String(decoding: raw, as: UTF8.self)) else { throw MetadataError.malformed }
                return .integer(number)
            default:
                return .bytes(try bytes())
            }
        }

        private mutating func bytes() throws -> Range<Int> {
            let start = offset
            try digits(endingWith: 58)
            guard let length = Int(String(decoding: data[start..<(offset - 1)], as: UTF8.self)),
                  length <= data.count - offset else { throw MetadataError.malformed }
            let result = offset..<(offset + length)
            offset += length
            return result
        }

        private mutating func digits(endingWith delimiter: UInt8) throws {
            let start = offset
            while let digit = current, (48...57).contains(digit) {
                guard offset - start < 20 else { throw MetadataError.malformed }
                offset += 1
            }
            guard offset > start, current == delimiter else { throw MetadataError.malformed }
            offset += 1
        }
    }
}
