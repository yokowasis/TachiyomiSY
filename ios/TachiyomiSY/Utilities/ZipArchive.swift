import Compression
import Foundation

/// Reads entries out of a ZIP archive (CBZ is just a ZIP of images).
/// Uses the Compression framework for raw DEFLATE, so no third-party dependency
/// is required.
final class ZipArchive {
    struct Entry {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    let url: URL
    private let data: Data
    private(set) var entries: [Entry] = []

    init(url: URL) throws {
        self.url = url
        self.data = try Data(contentsOf: url, options: .mappedIfSafe)
        try parseCentralDirectory()
    }

    /// Entry names that look like images, in natural page order.
    var imageEntries: [Entry] {
        entries
            .filter { entry in
                let ext = (entry.name as NSString).pathExtension.lowercased()
                return ["jpg", "jpeg", "png", "webp", "gif", "bmp", "heic", "avif"].contains(ext)
            }
            .filter { !$0.name.hasPrefix("__MACOSX/") && !$0.name.hasSuffix(".DS_Store") }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func read(_ entry: Entry) throws -> Data {
        let header = Int(readUInt32(at: entry.localHeaderOffset))
        guard header == 0x0403_4B50 else { throw SourceError.message("Corrupt ZIP entry") }
        let nameLength = Int(readUInt16(at: entry.localHeaderOffset + 26))
        let extraLength = Int(readUInt16(at: entry.localHeaderOffset + 28))
        let start = entry.localHeaderOffset + 30 + nameLength + extraLength
        guard start + entry.compressedSize <= data.count else { throw SourceError.message("Truncated ZIP entry") }
        let compressed = data.subdata(in: start ..< (start + entry.compressedSize))
        switch entry.method {
        case 0:
            return compressed
        case 8:
            return try Self.inflateRaw(compressed, expectedSize: entry.uncompressedSize)
        default:
            throw SourceError.message("Unsupported ZIP compression method \(entry.method)")
        }
    }

    func read(entryNamed name: String) throws -> Data {
        guard let entry = entries.first(where: { $0.name == name }) else { throw SourceError.notFound }
        return try read(entry)
    }

    // MARK: - Parsing

    private func parseCentralDirectory() throws {
        let eocdSignature: UInt32 = 0x0605_4B50
        let minimumEOCDSize = 22
        guard data.count >= minimumEOCDSize else { throw SourceError.message("Not a ZIP archive") }

        var eocdOffset = -1
        let lowerBound = max(0, data.count - 65_557)
        var i = data.count - minimumEOCDSize
        while i >= lowerBound {
            if readUInt32(at: i) == eocdSignature {
                eocdOffset = i
                break
            }
            i -= 1
        }
        guard eocdOffset >= 0 else { throw SourceError.message("Not a ZIP archive") }

        let entryCount = Int(readUInt16(at: eocdOffset + 10))
        var offset = Int(readUInt32(at: eocdOffset + 16))

        for _ in 0 ..< entryCount {
            guard offset + 46 <= data.count, readUInt32(at: offset) == 0x0201_4B50 else { break }
            let method = readUInt16(at: offset + 10)
            let compressedSize = Int(readUInt32(at: offset + 20))
            let uncompressedSize = Int(readUInt32(at: offset + 24))
            let nameLength = Int(readUInt16(at: offset + 28))
            let extraLength = Int(readUInt16(at: offset + 30))
            let commentLength = Int(readUInt16(at: offset + 32))
            let localHeaderOffset = Int(readUInt32(at: offset + 42))

            guard offset + 46 + nameLength <= data.count else { break }
            let name = String(decoding: data.subdata(in: (offset + 46) ..< (offset + 46 + nameLength)), as: UTF8.self)
            if !name.hasSuffix("/") {
                entries.append(
                    Entry(
                        name: name,
                        method: method,
                        compressedSize: compressedSize,
                        uncompressedSize: uncompressedSize,
                        localHeaderOffset: localHeaderOffset
                    )
                )
            }
            offset += 46 + nameLength + extraLength + commentLength
        }
        guard !entries.isEmpty else { throw SourceError.message("ZIP archive has no entries") }
    }

    private func readUInt16(at offset: Int) -> UInt16 {
        guard offset + 2 <= data.count else { return 0 }
        return data.withUnsafeBytes { raw in
            let base = raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
            return UInt16(base[0]) | (UInt16(base[1]) << 8)
        }
    }

    private func readUInt32(at offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        return data.withUnsafeBytes { raw in
            let base = raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
            return UInt32(base[0]) | (UInt32(base[1]) << 8) | (UInt32(base[2]) << 16) | (UInt32(base[3]) << 24)
        }
    }

    private static func inflateRaw(_ input: Data, expectedSize: Int) throws -> Data {
        if expectedSize == 0 { return Data() }
        var output = Data(count: expectedSize)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            input.withUnsafeBytes { src -> Int in
                guard let dstBase = dst.bindMemory(to: UInt8.self).baseAddress,
                      let srcBase = src.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_decode_buffer(
                    dstBase,
                    expectedSize,
                    srcBase,
                    input.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard written > 0 else { throw SourceError.message("Failed to inflate ZIP entry") }
        return output.prefix(written)
    }
}
