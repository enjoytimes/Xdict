import Compression
import Foundation

enum AppleDictError: Error, Equatable, CustomStringConvertible {
    case malformed(String)
    case unsupported(String)

    var description: String {
        switch self {
        case let .malformed(why): "malformed dictionary: \(why)"
        case let .unsupported(why): "unsupported dictionary: \(why)"
        }
    }
}

extension UnsafeRawBufferPointer {
    /// Little-endian reads at any alignment; the dictionaries pack their fields back to back.
    func le16(_ offset: Int) -> Int { Int(loadUnaligned(fromByteOffset: offset, as: UInt16.self).littleEndian) }
    func le32(_ offset: Int) -> Int { Int(loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian) }
}

enum Zlib {
    /// The most one stream may inflate to. The real dictionaries' largest chunk is about 0.5 MB; a file that declares more
    /// is damaged or not what this reader knows, and must not be able to ask for gigabytes.
    static let maxInflated = 64 * 1024 * 1024

    /// Inflates a zlib stream (2-byte header, deflate data, big-endian Adler-32). Apple's `COMPRESSION_ZLIB` is raw
    /// deflate, so the header is dropped and the checksum checked by hand: without it a corrupted stream can still
    /// inflate to the right length and parse. `size` is the inflated length when the file states it; otherwise the
    /// buffer grows until the stream fits.
    static func inflate(_ stream: UnsafeRawBufferPointer, size: Int?) throws -> [UInt8] {
        // Deflate, a window of at most 32 KB, no preset dictionary (which this reader could not supply).
        guard stream.count > 6, stream[0] & 0x0F == 8, stream[0] >> 4 <= 7, stream[1] & 0x20 == 0,
              (Int(stream[0]) << 8 | Int(stream[1])) % 31 == 0 else {
            throw AppleDictError.malformed("not a zlib stream this reader can read")
        }
        if let size, size > maxInflated { throw AppleDictError.malformed("a stream declares \(size) bytes, past the \(maxInflated) allowed") }
        let deflate = UnsafeRawBufferPointer(rebasing: stream[2 ..< stream.count - 4])
        var capacity = (size ?? max(64 * 1024, stream.count * 8)) + 1
        while true {
            // The spare byte tells an exact fit from output cut off at the end of the buffer.
            var out = [UInt8](repeating: 0, count: capacity)
            let written = out.withUnsafeMutableBytes { dst in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          deflate.bindMemory(to: UInt8.self).baseAddress!, deflate.count, nil, COMPRESSION_ZLIB)
            }
            if let size {
                guard written == size else { throw AppleDictError.malformed("inflated \(written) bytes, expected \(size)") }
            } else if written == capacity {
                guard capacity < maxInflated else { throw AppleDictError.malformed("stream inflates past \(maxInflated) bytes") }
                capacity *= 4
                continue
            } else if written == 0 {
                throw AppleDictError.malformed("stream does not inflate")
            }
            out.removeSubrange(written...)
            guard adler32(out) == stream.le32BigEndian(stream.count - 4) else { throw AppleDictError.malformed("checksum mismatch") }
            return out
        }
    }

    static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        bytes.withUnsafeBufferPointer { p in
            var i = 0
            while i < p.count {
                let end = min(i + 5552, p.count)
                while i < end { a &+= UInt32(p[i]); b &+= a; i += 1 }
                a %= 65521
                b %= 65521
            }
        }
        return b << 16 | a
    }
}

extension UnsafeRawBufferPointer {
    func le32BigEndian(_ offset: Int) -> UInt32 { loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian }
}

/// `Body.data`: a 64-byte header, then (from byte 96, up to the length declared at byte 64) chunks of
/// `[u32 n][u32 ?][u32 rawLength][zlib stream of n-8 bytes]`, each holding `[u32 size][XHTML entry]` records.
/// A chunk's id is its file position minus 64, which is what a key record's address names.
struct AppleBody {
    static let chunkBase = 64
    let data: Data
    let regionEnd: Int

    init(url: URL) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        let end: Int = try data.withUnsafeBytes { raw in
            guard raw.count >= 96 else { throw AppleDictError.malformed("Body.data too short") }
            return Self.chunkBase + raw.le32(64)
        }
        guard end <= data.count, end >= 96 else { throw AppleDictError.malformed("Body.data region \(end) beyond \(data.count)") }
        regionEnd = end
    }

    struct Chunk {
        let id: Int
        let streamStart: Int
        let streamLength: Int
        let rawLength: Int
    }

    /// Every chunk, in file order, with its framing validated against the declared region.
    func chunks() throws -> [Chunk] {
        try data.withUnsafeBytes { raw in
            var result: [Chunk] = []
            var pos = 96
            while pos < regionEnd {
                guard pos + 12 <= regionEnd else { throw AppleDictError.malformed("chunk header at \(pos) cut off") }
                let n = raw.le32(pos)
                guard n > 8, pos + 4 + n <= regionEnd else { throw AppleDictError.malformed("chunk at \(pos) of \(n) bytes overruns") }
                result.append(Chunk(id: pos - Self.chunkBase, streamStart: pos + 12, streamLength: n - 8, rawLength: raw.le32(pos + 8)))
                pos += 4 + n
            }
            guard pos == regionEnd else { throw AppleDictError.malformed("chunks end at \(pos), region at \(regionEnd)") }
            return result
        }
    }

    /// One chunk's records, decompressed.
    func inflate(_ chunk: Chunk) throws -> [UInt8] {
        try data.withUnsafeBytes { raw in
            try Zlib.inflate(UnsafeRawBufferPointer(rebasing: raw[chunk.streamStart ..< chunk.streamStart + chunk.streamLength]),
                             size: chunk.rawLength)
        }
    }

    /// The chunk that starts at `id`, found without walking the file.
    func chunk(id: Int) throws -> Chunk {
        // Checked by subtraction: an id from a damaged index must not overflow before it is compared.
        guard id >= 32, id <= regionEnd - Self.chunkBase - 12 else { throw AppleDictError.malformed("no chunk at \(id)") }
        let pos = id + Self.chunkBase
        return try data.withUnsafeBytes { raw in
            let n = raw.le32(pos)
            guard n > 8, n <= regionEnd - pos - 4 else { throw AppleDictError.malformed("chunk at \(id) of \(n) bytes overruns") }
            return Chunk(id: id, streamStart: pos + 12, streamLength: n - 8, rawLength: raw.le32(pos + 8))
        }
    }

    /// `[u32 size][payload]` records in a decompressed chunk; throws if they don't tile it exactly.
    static func records(in raw: [UInt8], _ body: (_ offset: Int, _ payload: UnsafeRawBufferPointer) throws -> Void) throws {
        try raw.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                guard offset + 4 <= bytes.count else { throw AppleDictError.malformed("record header at \(offset) cut off") }
                let size = bytes.le32(offset)
                guard offset + 4 + size <= bytes.count else { throw AppleDictError.malformed("record at \(offset) of \(size) bytes overruns") }
                try body(offset, UnsafeRawBufferPointer(rebasing: bytes[offset + 4 ..< offset + 4 + size]))
                offset += 4 + size
            }
        }
    }

    /// The single record at `offset` of an inflated chunk.
    static func record(in raw: [UInt8], at offset: Int) throws -> ArraySlice<UInt8> {
        try raw.withUnsafeBytes { bytes in
            guard offset >= 0, offset <= bytes.count - 4 else { throw AppleDictError.malformed("offset \(offset) outside chunk") }
            let size = bytes.le32(offset)
            guard size <= bytes.count - offset - 4 else { throw AppleDictError.malformed("record at \(offset) overruns") }
            return raw[offset + 4 ..< offset + 4 + size]
        }
    }
}

/// `KeyText.data`: a 72-byte header, then 8192-byte blocks `[u32 size][u32 ?][zlib stream of size-4 bytes][padding]`.
/// A block holds groups `[u32 size][u32 count][records]`; a record is `[u16 length][u32 offset][u32 chunk][u16 flag]`
/// followed by the bundle's variable fields, each `[u16 byteLength][UTF-16LE]`.
struct AppleKeyRecord: Equatable {
    var key: String
    var headword: String
    var title: String
    /// `xpointer(//*[@id='…'])` for a key that points inside an article, else empty.
    var anchor: String
    var extra: [String]
    var flag: Int
    var chunk: Int
    var offset: Int

    var anchorID: String? {
        guard !anchor.isEmpty else { return nil }
        let parts = anchor.split(separator: "'", omittingEmptySubsequences: false)
        return parts.count >= 3 ? String(parts[1]) : nil
    }
}

struct AppleKeyText {
    static let blockSize = 8192
    static let headerSize = 72
    let data: Data
    let fieldCount: Int

    init(url: URL, fieldCount: Int) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        self.fieldCount = fieldCount
        guard data.count >= Self.headerSize else { throw AppleDictError.malformed("KeyText.data too short") }
    }

    /// Streams every record. Blocks are independent, so the caller may also walk `blockStarts` in parallel.
    var blockStarts: [Int] { Array(stride(from: Self.headerSize, to: data.count, by: Self.blockSize)) }

    func records(inBlockAt start: Int, _ body: (AppleKeyRecord) throws -> Void) throws {
        try data.withUnsafeBytes { file in
            let blockEnd = min(start + Self.blockSize, file.count)
            guard start + 8 <= blockEnd else { throw AppleDictError.malformed("block at \(start) cut off") }
            let size = file.le32(start)
            guard size > 4 + 6, start + 4 + size <= blockEnd else { throw AppleDictError.malformed("block at \(start) declares \(size)") }
            let raw = try Zlib.inflate(UnsafeRawBufferPointer(rebasing: file[start + 8 ..< start + 4 + size]), size: nil)
            try raw.withUnsafeBytes { bytes in
                var o = 0
                while o < bytes.count {
                    guard o + 8 <= bytes.count else { throw AppleDictError.malformed("group header at \(o) cut off") }
                    let end = o + 4 + bytes.le32(o)
                    let count = bytes.le32(o + 4)
                    guard end <= bytes.count else { throw AppleDictError.malformed("group at \(o) overruns") }
                    var r = o + 8
                    for _ in 0 ..< count {
                        guard r + 12 <= end else { throw AppleDictError.malformed("record at \(r) cut off") }
                        let recordEnd = r + 2 + bytes.le16(r)
                        guard recordEnd <= end else { throw AppleDictError.malformed("record at \(r) overruns its group") }
                        var cursor = r + 12
                        var values: [String] = []
                        values.reserveCapacity(fieldCount)
                        for _ in 0 ..< fieldCount {
                            guard cursor + 2 <= recordEnd else { throw AppleDictError.malformed("field at \(cursor) cut off") }
                            let n = bytes.le16(cursor)
                            cursor += 2
                            guard cursor + n <= recordEnd, n % 2 == 0 else { throw AppleDictError.malformed("field at \(cursor) overruns") }
                            // Read unit by unit: a record need not start on an even byte, and a trap here would end the launch.
                            var units = [UInt16]()
                            units.reserveCapacity(n / 2)
                            var u = cursor
                            while u < cursor + n { units.append(UInt16(truncatingIfNeeded: bytes.le16(u))); u += 2 }
                            values.append(String(decoding: units, as: UTF16.self))
                            cursor += n
                        }
                        guard cursor == recordEnd else { throw AppleDictError.malformed("record at \(r) has \(recordEnd - cursor) stray bytes") }
                        try body(AppleKeyRecord(key: values[0], headword: values[1], title: values[2], anchor: values[3],
                                                extra: Array(values.dropFirst(4)), flag: bytes.le16(r + 10),
                                                chunk: bytes.le32(r + 6), offset: bytes.le32(r + 2)))
                        r = recordEnd
                    }
                    guard r == end else { throw AppleDictError.malformed("group at \(o) has \(end - r) stray bytes") }
                    o = end
                }
            }
        }
    }
}
