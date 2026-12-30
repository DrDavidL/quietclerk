import Compression
import Foundation

/// Reads single entries from a ZIP archive held entirely in memory.
///
/// It is deliberately narrow: no ZIP64, no multi-disk archives, no encryption, and only the stored
/// and deflate methods. Every offset is bounds-checked against the buffer, and inflation stops as
/// soon as the real output passes the caller's limit, whatever size the archive declares.
struct ZipArchiveReader {
    enum Failure: Error, Equatable {
        case notAZipArchive
        case unsupported
        case malformed
        case tooManyEntries
        case entryTooLarge
        case entryNotFound
    }

    struct Entry: Equatable {
        let name: String
        let flags: UInt16
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int

        /// Not encrypted, and stored or deflated.
        var isReadable: Bool { flags & 0x0001 == 0 && (method == 0 || method == 8) }
    }

    /// Where the central directory is.
    struct EndRecord: Equatable {
        let entryCount: Int
        let centralOffset: Int
        let centralSize: Int
    }

    private static let endOfCentralDirectorySignature: UInt32 = 0x0605_4B50
    private static let zip64LocatorSignature: UInt32 = 0x0706_4B50
    private static let centralHeaderSignature: UInt32 = 0x0201_4B50
    private static let localHeaderSignature: UInt32 = 0x0403_4B50
    private static let endRecordSize = 22
    private static let maxCommentSize = 0xFFFF
    /// The end record is within this many bytes of the end of the file (with a ZIP64 locator before it).
    static let maxEndRecordSpan = 20 + endRecordSize + maxCommentSize
    /// A local header without its name and extra field.
    static let localHeaderSize = 30

    let bytes: [UInt8]
    let entries: [Entry]

    init(bytes: [UInt8], maxEntries: Int) throws {
        self.bytes = bytes
        let end = try Self.endRecord(in: bytes, at: 0, maxEntries: maxEntries)
        entries = try Self.directory(
            Array(bytes[end.centralOffset..<(end.centralOffset + end.centralSize)]), count: end.entryCount)
    }

    /// Reads the end record from `bytes`, the last part of a file starting at offset `base`. The
    /// directory it returns lies within the file, before the end record.
    static func endRecord(in bytes: [UInt8], at base: Int, maxEntries: Int) throws -> EndRecord {
        let end = try findEndRecord(in: bytes)

        if end >= 20, try Self.u32(bytes, end - 20) == Self.zip64LocatorSignature {
            throw Failure.unsupported
        }
        let diskNumber = try Self.u16(bytes, end + 4)
        let centralDisk = try Self.u16(bytes, end + 6)
        let entriesOnDisk = try Self.u16(bytes, end + 8)
        let totalEntries = try Self.u16(bytes, end + 10)
        let centralSize = try Self.u32(bytes, end + 12)
        let centralOffset = try Self.u32(bytes, end + 16)

        if diskNumber == 0xFFFF || centralDisk == 0xFFFF || entriesOnDisk == 0xFFFF
            || totalEntries == 0xFFFF || centralSize == 0xFFFF_FFFF || centralOffset == 0xFFFF_FFFF
        {
            throw Failure.unsupported
        }
        guard diskNumber == 0, centralDisk == 0, entriesOnDisk == totalEntries else {
            throw Failure.unsupported
        }
        guard Int(totalEntries) <= maxEntries else { throw Failure.tooManyEntries }

        let start = Int(centralOffset)
        let size = Int(centralSize)
        guard start <= base + end, size <= base + end - start else { throw Failure.malformed }
        return EndRecord(entryCount: Int(totalEntries), centralOffset: start, centralSize: size)
    }

    /// Parses a central directory, given exactly its bytes.
    static func directory(_ bytes: [UInt8], count: Int) throws -> [Entry] {
        var parsed: [Entry] = []
        parsed.reserveCapacity(count)
        var cursor = 0
        for _ in 0..<count {
            guard try Self.u32(bytes, cursor) == Self.centralHeaderSignature else {
                throw Failure.malformed
            }
            let flags = try Self.u16(bytes, cursor + 8)
            let method = try Self.u16(bytes, cursor + 10)
            let compressed = try Self.u32(bytes, cursor + 20)
            let uncompressed = try Self.u32(bytes, cursor + 24)
            let nameLength = Int(try Self.u16(bytes, cursor + 28))
            let extraLength = Int(try Self.u16(bytes, cursor + 30))
            let commentLength = Int(try Self.u16(bytes, cursor + 32))
            let localOffset = try Self.u32(bytes, cursor + 42)
            if compressed == 0xFFFF_FFFF || uncompressed == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                throw Failure.unsupported
            }
            let nameStart = cursor + 46
            let next = nameStart + nameLength + extraLength + commentLength
            guard next <= bytes.count else { throw Failure.malformed }
            let name = String(decoding: bytes[nameStart..<(nameStart + nameLength)], as: UTF8.self)
            parsed.append(
                Entry(
                    name: name,
                    flags: flags,
                    method: method,
                    compressedSize: Int(compressed),
                    uncompressedSize: Int(uncompressed),
                    localHeaderOffset: Int(localOffset)
                )
            )
            cursor = next
        }
        return parsed
    }

    /// The length of the extra field in `header` (a local header with its name), or nil unless it
    /// describes the same part as `entry`. With a data descriptor (flag bit 3) its sizes may be zero;
    /// sizes it does give must agree.
    static func extraLength(ofLocalHeader header: [UInt8], matching entry: Entry) -> Int? {
        guard let signature = try? u32(header, 0), signature == localHeaderSignature,
            let flags = try? u16(header, 6), let method = try? u16(header, 8),
            let compressed = try? u32(header, 18), let uncompressed = try? u32(header, 22),
            let nameLength = try? u16(header, 26), let extraLength = try? u16(header, 28),
            method == entry.method, flags & 0x0001 == 0,
            header.count == localHeaderSize + Int(nameLength),
            String(decoding: header[localHeaderSize...], as: UTF8.self).utf8.elementsEqual(entry.name.utf8)
        else { return nil }
        let sizesMayBeLeftOut = (flags | entry.flags) & 0x0008 != 0
        func agrees(_ size: UInt32, _ expected: Int) -> Bool {
            Int(size) == expected || (sizesMayBeLeftOut && size == 0)
        }
        guard agrees(compressed, entry.compressedSize), agrees(uncompressed, entry.uncompressedSize) else { return nil }
        return Int(extraLength)
    }

    /// Returns the bytes of the named entry, or throws. Never returns more than `maxBytes` bytes.
    func contents(of name: String, maxBytes: Int) throws -> [UInt8] {
        guard let entry = entries.first(where: { $0.name == name }) else {
            throw Failure.entryNotFound
        }
        return try contents(of: entry, maxBytes: maxBytes)
    }

    /// The bytes of `entry`, one of `entries`. `meter`, when given, is charged for all output and
    /// stops the work when it runs out.
    func contents(of entry: Entry, maxBytes: Int, meter: WorkMeter? = nil) throws -> [UInt8] {
        guard entry.flags & 0x0001 == 0 else { throw Failure.unsupported }  // encrypted
        guard entry.uncompressedSize <= maxBytes else { throw Failure.entryTooLarge }

        let local = entry.localHeaderOffset
        guard try Self.u32(bytes, local) == Self.localHeaderSignature else {
            throw Failure.malformed
        }
        let nameLength = Int(try Self.u16(bytes, local + 26))
        let extraLength = Int(try Self.u16(bytes, local + 28))
        let dataStart = local + 30 + nameLength + extraLength
        guard dataStart <= bytes.count, entry.compressedSize <= bytes.count - dataStart else {
            throw Failure.malformed
        }
        let payload = bytes[dataStart..<(dataStart + entry.compressedSize)]

        let output: [UInt8]
        switch entry.method {
        case 0:
            // Stored: the payload is the content. Check its real size before copying it.
            guard payload.count <= maxBytes else { throw Failure.entryTooLarge }
            guard payload.count == entry.uncompressedSize else { throw Failure.malformed }
            if let meter, !meter.charge(payload.count) { throw Failure.entryTooLarge }
            output = Array(payload)
        case 8:
            output = try Self.inflate(payload, maxOutput: maxBytes, meter: meter)
        default:
            throw Failure.unsupported
        }
        guard output.count == entry.uncompressedSize else { throw Failure.malformed }
        return output
    }

    /// Raw DEFLATE (RFC 1951) decoding that fails once real output exceeds `maxOutput`.
    static func inflate(_ input: ArraySlice<UInt8>, maxOutput: Int, meter: WorkMeter? = nil) throws -> [UInt8] {
        guard !input.isEmpty else { throw Failure.malformed }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            == COMPRESSION_STATUS_OK
        else {
            throw Failure.malformed
        }
        defer { compression_stream_destroy(stream) }

        let chunkSize = 64 * 1024
        let chunk = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { chunk.deallocate() }

        var output: [UInt8] = []
        return try input.withUnsafeBufferPointer { source -> [UInt8] in
            guard let base = source.baseAddress else { throw Failure.malformed }
            stream.pointee.src_ptr = base
            stream.pointee.src_size = source.count
            while true {
                stream.pointee.dst_ptr = chunk
                stream.pointee.dst_size = chunkSize
                let unread = stream.pointee.src_size
                let status = compression_stream_process(
                    stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.pointee.dst_size
                if let meter, !meter.charge(produced) { throw Failure.entryTooLarge }
                if output.count + produced > maxOutput { throw Failure.entryTooLarge }
                output.append(contentsOf: UnsafeBufferPointer(start: chunk, count: produced))
                switch status {
                case COMPRESSION_STATUS_END:
                    return output
                case COMPRESSION_STATUS_OK:
                    // No progress without reaching the end of the stream: truncated data.
                    if produced == 0 && (stream.pointee.src_size == 0 || stream.pointee.src_size == unread) {
                        throw Failure.malformed
                    }
                default:
                    throw Failure.malformed
                }
            }
        }
    }

    private static func findEndRecord(in bytes: [UInt8]) throws -> Int {
        guard bytes.count >= endRecordSize else { throw Failure.notAZipArchive }
        let last = bytes.count - endRecordSize
        let first = max(0, last - maxCommentSize)
        var index = last
        while index >= first {
            if try u32(bytes, index) == endOfCentralDirectorySignature {
                let commentLength = Int(try u16(bytes, index + 20))
                if index + endRecordSize + commentLength == bytes.count { return index }
            }
            index -= 1
        }
        throw Failure.notAZipArchive
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) throws -> UInt16 {
        guard offset >= 0, offset <= bytes.count - 2 else { throw Failure.malformed }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) throws -> UInt32 {
        guard offset >= 0, offset <= bytes.count - 4 else { throw Failure.malformed }
        return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }
}
