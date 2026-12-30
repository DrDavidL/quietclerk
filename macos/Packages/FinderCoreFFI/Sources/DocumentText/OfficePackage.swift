import Foundation

/// The parts of a PowerPoint or Excel file that hold its text, and a way to read only those.
///
/// These files are ZIP archives that are often mostly pictures. `textParts` copies the still-compressed
/// text parts into a small archive without decompressing or parsing anything, so the app can hand
/// just that to the sandboxed helper, whatever the size of the file.
public enum OfficePackage {
    /// Reads one range of the file, or throws when it can't all be read.
    public typealias RangeReader = (Range<Int>) throws -> [UInt8]

    /// A small ZIP with the text parts of the file of `size` bytes, or nil when it has none or is not
    /// a usable package. Errors from `read` are passed on. At most `maxFileBytes` are copied; parts
    /// that don't fit are left out, later slides and notes first.
    public static func textParts(
        size: Int, kind: DocumentText.Kind, limits: DocumentTextLimits = DocumentTextLimits(), read: RangeReader
    ) throws -> [UInt8]? {
        let tail = try read(max(0, size - ZipArchiveReader.maxEndRecordSpan)..<size)
        guard let end = try? ZipArchiveReader.endRecord(
            in: tail, at: size - tail.count, maxEntries: limits.maxZipEntries),
            end.centralSize <= limits.maxZipDirectoryBytes
        else { return nil }
        let directory = try read(end.centralOffset..<(end.centralOffset + end.centralSize))
        guard let entries = try? ZipArchiveReader.directory(directory, count: end.entryCount) else { return nil }

        var package = ZipWriter()
        var taken: [Range<Int>] = []
        var remaining = limits.maxFileBytes
        for entry in parts(in: entries, kind: kind) {
            guard entry.isReadable, entry.uncompressedSize <= limits.maxXMLBytes else { continue }
            let nameLength = entry.name.utf8.count
            // Charged before reading: the payload, and more than the headers written for it.
            let cost = entry.compressedSize + 2 * nameLength + 128
            guard cost <= remaining else { continue }
            let headerEnd = entry.localHeaderOffset + ZipArchiveReader.localHeaderSize + nameLength
            guard headerEnd <= end.centralOffset else { continue }
            let header = try read(entry.localHeaderOffset..<headerEnd)
            // The header in front of the data must describe the same part as the directory does.
            guard let extraLength = ZipArchiveReader.extraLength(ofLocalHeader: header, matching: entry) else { continue }
            let start = headerEnd + extraLength
            guard entry.compressedSize <= end.centralOffset - start else { continue }
            let span = entry.localHeaderOffset..<(start + entry.compressedSize)
            // Parts that share bytes only occur in crafted files.
            guard !taken.contains(where: { $0.overlaps(span) }) else { return nil }
            taken.append(span)
            remaining -= cost
            package.add(entry, payload: try read(start..<(start + entry.compressedSize)))
        }
        return package.isEmpty ? nil : package.finished()
    }

    /// The text parts in reading order: slides, SmartArt, then speaker notes; or sheet names, the
    /// shared text of all cells, then the sheets themselves. Within a group they go by the number in
    /// their name. (A deck's own slide order would matter only once the text limit cuts it.)
    static func parts(in entries: [ZipArchiveReader.Entry], kind: DocumentText.Kind) -> [ZipArchiveReader.Entry] {
        var seen = Set<String>()
        return entries
            .compactMap { entry -> (group: Int, number: Int, entry: ZipArchiveReader.Entry)? in
                guard let group = group(of: entry.name.lowercased(), kind: kind),
                    seen.insert(entry.name.lowercased()).inserted
                else { return nil }
                return (group, number(in: entry.name), entry)
            }
            .sorted { ($0.group, $0.number, $0.entry.name) < ($1.group, $1.number, $1.entry.name) }
            .map(\.entry)
    }

    /// `name` is lowercase: some writers spell it `xl/SharedStrings.xml`.
    private static func group(of name: String, kind: DocumentText.Kind) -> Int? {
        func isPart(_ folder: String, prefix: String = "") -> Bool {
            guard name.hasPrefix(folder + prefix), name.hasSuffix(".xml") else { return false }
            return !name.dropFirst(folder.count).contains("/")
        }
        switch kind {
        case .pptx:
            if isPart("ppt/slides/") { return 0 }
            if isPart("ppt/diagrams/", prefix: "data") { return 1 }
            return isPart("ppt/notesslides/") ? 2 : nil
        case .xlsx:
            if name == "xl/workbook.xml" { return 0 }
            if name == "xl/sharedstrings.xml" { return 1 }
            return isPart("xl/worksheets/") ? 2 : nil
        case .pdf, .docx: return nil
        }
    }

    private static func number(in name: String) -> Int {
        let digits = name.dropLast(4).reversed().prefix { $0.isASCII && $0.isNumber }
        return Int(String(digits.reversed())) ?? Int.max
    }
}

/// Writes a ZIP from parts that are already compressed.
private struct ZipWriter {
    private var output: [UInt8] = []
    private var directory: [UInt8] = []
    private var count = 0

    var isEmpty: Bool { count == 0 }

    /// `entry` has been checked: its sizes come from 32-bit fields and the total stays far below them.
    mutating func add(_ entry: ZipArchiveReader.Entry, payload: [UInt8]) {
        let name = Array(entry.name.utf8)
        let offset = output.count
        // Version, flags (UTF-8 name, sizes in the header), method, time, date, checksum (unused).
        let shared = le16(20) + le16(0x0800) + le16(Int(entry.method)) + le32(0) + le32(0)
            + le32(entry.compressedSize) + le32(entry.uncompressedSize) + le16(name.count) + le16(0)
        output += le32(0x0403_4B50) + shared + name + payload
        directory += le32(0x0201_4B50) + le16(20) + shared + le16(0) + le16(0) + le16(0) + le32(0) + le32(offset) + name
        count += 1
    }

    func finished() -> [UInt8] {
        output + directory + le32(0x0605_4B50) + le16(0) + le16(0) + le16(count) + le16(count)
            + le32(directory.count) + le32(output.count) + le16(0)
    }

    private func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)] }
    private func le32(_ value: Int) -> [UInt8] { le16(value & 0xFFFF) + le16((value >> 16) & 0xFFFF) }
}

/// One file's allowance of decompressed bytes and time, shared by all its parts. What a part used
/// counts even when the part turns out to be broken.
final class WorkMeter {
    private var bytesLeft: Int
    private let deadline: ContinuousClock.Instant
    private let now: () -> ContinuousClock.Instant
    private(set) var isTimedOut = false

    init(maxBytes: Int, time: Duration, now: @escaping () -> ContinuousClock.Instant) {
        bytesLeft = maxBytes
        self.now = now
        deadline = now().advanced(by: time)
    }

    /// False once either allowance is used up.
    var hasWorkLeft: Bool { bytesLeft > 0 && !checkTimedOut() }

    func checkTimedOut() -> Bool {
        if !isTimedOut && now() >= deadline { isTimedOut = true }
        return isTimedOut
    }

    /// Records decompressed bytes; false when that ends the allowance.
    func charge(_ bytes: Int) -> Bool {
        bytesLeft -= bytes
        return bytesLeft >= 0 && !checkTimedOut()
    }
}
