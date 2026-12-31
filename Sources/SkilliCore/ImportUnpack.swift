import Compression
import Foundation

/// Compressed bytes from a file somebody else made, unpacked in memory
/// within bounds: what a migration file (`ImportFile`) is read with. The
/// output is counted as it comes, never trusted from a header, so a small
/// file that unpacks to gigabytes stops at the limit.
enum ImportUnpack {
    /// Deflate's raw stream (RFC 1951), whole: one that stops early, or
    /// with bytes left after its end, is damaged.
    static func inflate(_ data: Data, limit: Int) throws -> Data {
        guard !data.isEmpty else { throw ImportFailure.damaged }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ImportFailure.damaged
        }
        defer { compression_stream_destroy(stream) }
        let size = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer {
            // What was encrypted passes through here.
            memset_s(buffer, size, 0, size)
            buffer.deallocate()
        }
        var output = Data()
        try data.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            guard let start = source.bindMemory(to: UInt8.self).baseAddress else { throw ImportFailure.damaged }
            stream.pointee.src_ptr = start
            stream.pointee.src_size = source.count
            while true {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = size
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let made = size - stream.pointee.dst_size
                guard output.count + made <= limit else { throw ImportFailure.tooLarge }
                output.append(buffer, count: made)
                switch status {
                case COMPRESSION_STATUS_END:
                    guard stream.pointee.src_size == 0 else { throw ImportFailure.damaged }
                    return
                case COMPRESSION_STATUS_OK where made > 0:
                    continue
                default:
                    throw ImportFailure.damaged
                }
            }
        }
        return output
    }

    static func isGzip(_ data: Data) -> Bool {
        data.starts(with: [0x1F, 0x8B])
    }

    /// One gzip member (RFC 1952), its checksum and length verified.
    static func gunzip(_ data: Data, limit: Int) throws -> Data {
        let bytes = [UInt8](data.prefix(70_000))
        guard data.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8, bytes[3] & 0xE0 == 0 else { throw ImportFailure.damaged }
        let flags = bytes[3]
        var start = 10
        func skipText() throws {
            guard let end = bytes[min(start, bytes.count)...].firstIndex(of: 0) else { throw ImportFailure.damaged }
            start = end + 1
        }
        if flags & 4 != 0 {
            guard bytes.count >= start + 2 else { throw ImportFailure.damaged }
            start += 2 + Int(bytes[start]) + Int(bytes[start + 1]) << 8
        }
        if flags & 8 != 0 { try skipText() }
        if flags & 16 != 0 { try skipText() }
        if flags & 2 != 0 { start += 2 }
        guard start < data.count - 8 else { throw ImportFailure.damaged }
        let base = data.startIndex
        let output = try inflate(data.subdata(in: base + start..<data.endIndex - 8), limit: limit)
        let trailer = data.subdata(in: data.endIndex - 8..<data.endIndex)
        guard uint32(trailer, at: 0) == crc32(output), uint32(trailer, at: 4) == UInt32(truncatingIfNeeded: output.count) else {
            throw ImportFailure.damaged
        }
        return output
    }

    /// Little-endian, `offset` from the data's first byte; the caller
    /// checked there are enough.
    static func uint32(_ data: Data, at offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(data[data.startIndex + offset + $1]) << UInt32(8 * $1) }
    }

    static func uint16(_ data: Data, at offset: Int) -> Int {
        Int(data[data.startIndex + offset]) | Int(data[data.startIndex + offset + 1]) << 8
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { value, _ in value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
    }

    static func crc32(_ data: Data) -> UInt32 {
        crcTable.withUnsafeBufferPointer { table in
            data.withUnsafeBytes { bytes in
                var crc: UInt32 = 0xFFFF_FFFF
                for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
                return crc ^ 0xFFFF_FFFF
            }
        }
    }
}

/// A zip's files read in memory (an Alfred collection): nothing is ever
/// written to disk from it, and no tool is run. Plain zips only: no zip64,
/// no encryption, stored or deflated.
struct ImportZip {
    struct Entry: Equatable {
        let name: String
        fileprivate let method: Int
        fileprivate let crc: UInt32
        fileprivate let packed: Int
        fileprivate let size: Int
        fileprivate let offset: Int
    }

    static let mostEntries = 10_000

    let entries: [Entry]
    private let data: Data
    /// What may still be unpacked, all entries together.
    private var left: Int

    static func isZip(_ data: Data) -> Bool {
        data.starts(with: [0x50, 0x4B, 0x03, 0x04]) || data.starts(with: [0x50, 0x4B, 0x05, 0x06])
    }

    init(_ file: Data, limit: Int) throws {
        // From index 0, whatever it was cut from.
        let data = Data(file)
        // The end record: 22 bytes, then a comment of at most 65,535.
        guard data.count >= 22 else { throw ImportFailure.damaged }
        let earliest = max(0, data.count - 22 - 65_535)
        guard let end = stride(from: data.count - 22, through: earliest, by: -1).first(where: { offset in
            data[offset] == 0x50 && ImportUnpack.uint32(data, at: offset) == 0x0605_4B50
                && ImportUnpack.uint16(data, at: offset + 20) == data.count - offset - 22
        }) else { throw ImportFailure.damaged }
        let count = ImportUnpack.uint16(data, at: end + 10)
        let size = Int(ImportUnpack.uint32(data, at: end + 12))
        let start = Int(ImportUnpack.uint32(data, at: end + 16))
        // One disk; 0xFFFF and 0xFFFFFFFF would be zip64's.
        guard ImportUnpack.uint16(data, at: end + 4) == 0, ImportUnpack.uint16(data, at: end + 8) == count, start + size <= end else {
            throw ImportFailure.damaged
        }
        guard count <= Self.mostEntries else { throw ImportFailure.tooMany }
        var entries: [Entry] = []
        var at = start
        for _ in 0..<count {
            guard at + 46 <= end, ImportUnpack.uint32(data, at: at) == 0x0201_4B50 else { throw ImportFailure.damaged }
            let nameLength = ImportUnpack.uint16(data, at: at + 28)
            let next = at + 46 + nameLength + ImportUnpack.uint16(data, at: at + 30) + ImportUnpack.uint16(data, at: at + 32)
            guard next <= end, let name = String(data: data.subdata(in: at + 46..<at + 46 + nameLength), encoding: .utf8) else {
                throw ImportFailure.damaged
            }
            // Bit 0: encrypted. A path that leaves its folder has no place
            // in an honest archive, even one never written to disk; a link
            // (Unix's mode, in the high half of the attributes) neither.
            let flags = ImportUnpack.uint16(data, at: at + 8)
            let isLink = ImportUnpack.uint16(data, at: at + 40) & Int(S_IFMT) == Int(S_IFLNK)
            guard flags & 1 == 0, !isLink, Self.isPlain(name) else { throw ImportFailure.damaged }
            let entry = Entry(name: name, method: ImportUnpack.uint16(data, at: at + 10), crc: ImportUnpack.uint32(data, at: at + 16),
                              packed: Int(ImportUnpack.uint32(data, at: at + 20)), size: Int(ImportUnpack.uint32(data, at: at + 24)),
                              offset: Int(ImportUnpack.uint32(data, at: at + 42)))
            // The file's own header says the same, or two readers of this
            // archive would see two files.
            let local = entry.offset
            guard local + 30 + nameLength <= start, ImportUnpack.uint32(data, at: local) == 0x0403_4B50,
                  ImportUnpack.uint16(data, at: local + 6) == flags, ImportUnpack.uint16(data, at: local + 8) == entry.method,
                  ImportUnpack.uint16(data, at: local + 26) == nameLength,
                  data[local + 30..<local + 30 + nameLength].elementsEqual(data[at + 46..<at + 46 + nameLength]) else { throw ImportFailure.damaged }
            // Bit 3: the checksum and the sizes come after the file, which
            // its header was written before.
            if flags & 8 == 0 {
                guard ImportUnpack.uint32(data, at: local + 14) == entry.crc, Int(ImportUnpack.uint32(data, at: local + 18)) == entry.packed,
                      Int(ImportUnpack.uint32(data, at: local + 22)) == entry.size else { throw ImportFailure.damaged }
            }
            entries.append(entry)
            at = next
        }
        self.data = data
        self.entries = entries
        left = limit
    }

    /// No absolute path, no "..", no backslash, no control character.
    static func isPlain(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("/") && !name.contains("\\")
            && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
            && !name.split(separator: "/").contains("..")
    }

    /// A file's bytes, counted against the archive's limit.
    mutating func read(_ entry: Entry) throws -> Data {
        guard entry.size <= left else { throw ImportFailure.tooLarge }
        // Its header was checked with the directory (`init`).
        let start = entry.offset + 30 + ImportUnpack.uint16(data, at: entry.offset + 26) + ImportUnpack.uint16(data, at: entry.offset + 28)
        guard start + entry.packed <= data.count else { throw ImportFailure.damaged }
        let packed = data.subdata(in: start..<start + entry.packed)
        let output: Data
        switch entry.method {
        case 0: output = packed
        case 8: output = try ImportUnpack.inflate(packed, limit: left)
        default: throw ImportFailure.damaged
        }
        guard output.count == entry.size, ImportUnpack.crc32(output) == entry.crc else { throw ImportFailure.damaged }
        left -= output.count
        return output
    }
}
