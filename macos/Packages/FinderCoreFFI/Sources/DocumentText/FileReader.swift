import Darwin
import Foundation

/// Reads files for indexing without ever downloading cloud-only (dataless) files.
public enum FileReader {
    public enum ReadResult: Equatable, Sendable {
        case bytes([UInt8])
        /// A cloud-only placeholder; reading it would start a download.
        case dataless
        /// Missing, not a regular file, or larger than the cap. Retrying gives the same answer.
        case permanentFailure
        /// An I/O or permission error that may clear later.
        case transientFailure
    }

    /// Reads a regular file through one descriptor, refusing it once more than `maxBytes` arrive.
    /// Dataless files are detected with `fstat` and never read, and materialization is switched off
    /// for this thread while reading, so even a race cannot trigger a download.
    public static func read(_ url: URL, maxBytes: Int) -> ReadResult {
        withOpenFile(url, maxBytes: maxBytes, otherwise: ReadResult.transientFailure) { opened in
            switch opened {
            case .failure(let failure): return failure.readResult
            case .success(let (descriptor, size)):
                guard size <= maxBytes else { return .permanentFailure }
                return readAll(descriptor, size: size, maxBytes: maxBytes)
            }
        }
    }

    /// Like `read(_:maxBytes:)`, and also returns the stamp of the file actually opened, so a
    /// caller can check that the bytes belong to the version it saw earlier.
    public static func readStamped(_ url: URL, maxBytes: Int) -> (ReadResult, FileStamp?) {
        var stamp: FileStamp?
        let result = withOpenFile(url, maxBytes: maxBytes, otherwise: ReadResult.transientFailure, stamp: &stamp) { opened in
            switch opened {
            case .failure(let failure): return failure.readResult
            case .success(let (descriptor, size)):
                guard size <= maxBytes else { return .permanentFailure }
                return readAll(descriptor, size: size, maxBytes: maxBytes)
            }
        }
        return (result, stamp)
    }

    /// Lets `assemble` read any ranges of the file and returns the bytes it puts together, with the
    /// same checks as `read` and the stamp of the file actually opened. `assemble` gets the file's
    /// size and is responsible for how much it reads; nil from it is a final answer about this file.
    /// A range that can't be read in full ends the read.
    public static func readStamped(
        _ url: URL, assemble: (Int, (Range<Int>) throws -> [UInt8]) throws -> [UInt8]?
    ) -> (ReadResult, FileStamp?) {
        var stamp: FileStamp?
        let result = withOpenFile(url, maxBytes: 0, otherwise: ReadResult.transientFailure, stamp: &stamp) { opened in
            switch opened {
            case .failure(let failure): return failure.readResult
            case .success(let (descriptor, size)):
                do {
                    let bytes = try assemble(size) { range in
                        guard range.lowerBound >= 0, range.upperBound <= size else { throw OpenFailure.permanentFailure }
                        return try readRange(descriptor, range)
                    }
                    return bytes.map(ReadResult.bytes) ?? .permanentFailure
                } catch {
                    return (error as? OpenFailure)?.readResult ?? .permanentFailure
                }
            }
        }
        return (result, stamp)
    }

    private static func readRange(_ descriptor: Int32, _ range: Range<Int>) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: range.count)
        var filled = 0
        while filled < bytes.count {
            let count = bytes.withUnsafeMutableBytes { buffer in
                pread(descriptor, buffer.baseAddress! + filled, buffer.count - filled, off_t(range.lowerBound + filled))
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0 { throw errno == EDEADLK ? OpenFailure.dataless : OpenFailure.transientFailure }
            if count == 0 { throw OpenFailure.transientFailure }  // the file shrank
            filled += count
        }
        return bytes
    }

    /// Like `read(_:maxBytes:ranges:)`, and also returns the stamp of the file actually opened.
    public static func readStamped(
        _ url: URL, maxBytes: Int, ranges plan: (Int) -> [Range<Int>]?
    ) -> (RangesResult, FileStamp?) {
        var stamp: FileStamp?
        let result = readRanges(url, maxBytes: maxBytes, plan: plan, stamp: &stamp)
        return (result, stamp)
    }

    public enum RangesResult: Equatable, Sendable {
        /// One chunk per requested range, in order (clipped to the file's size).
        case chunks([[UInt8]])
        case dataless
        case permanentFailure
        case transientFailure
    }

    /// Reads only the byte ranges `plan` chooses for the file's size (for example a head and a
    /// tail), with the same checks as `read`. `maxBytes` caps the bytes actually read, so ranges
    /// may sample a larger file; when `plan` returns nil the whole file is read as one chunk and
    /// must itself fit in `maxBytes`.
    public static func read(_ url: URL, maxBytes: Int, ranges plan: (Int) -> [Range<Int>]?) -> RangesResult {
        readRanges(url, maxBytes: maxBytes, plan: plan, stamp: nil)
    }

    private static func readRanges(
        _ url: URL, maxBytes: Int, plan: (Int) -> [Range<Int>]?, stamp: UnsafeMutablePointer<FileStamp?>?
    ) -> RangesResult {
        withOpenFile(url, maxBytes: maxBytes, otherwise: RangesResult.transientFailure, stamp: stamp) { opened in
            let descriptor: Int32
            let size: Int
            switch opened {
            case .failure(.dataless): return .dataless
            case .failure(.permanentFailure): return .permanentFailure
            case .failure: return .transientFailure
            case .success(let (openedDescriptor, openedSize)):
                descriptor = openedDescriptor
                size = openedSize
            }
            guard let ranges = plan(size) else {
                guard size <= maxBytes else { return .permanentFailure }
                switch readAll(descriptor, size: size, maxBytes: maxBytes) {
                case .bytes(let bytes): return .chunks([bytes])
                case .dataless: return .dataless
                case .permanentFailure: return .permanentFailure
                case .transientFailure: return .transientFailure
                }
            }
            var chunks: [[UInt8]] = []
            var total = 0
            for range in ranges {
                let lower = min(max(range.lowerBound, 0), size)
                let upper = min(max(range.upperBound, lower), size)
                let length = upper - lower
                if length > maxBytes - total { return .permanentFailure }
                total += length
                var chunk = [UInt8](repeating: 0, count: upper - lower)
                var filled = 0
                while filled < chunk.count {
                    let count = chunk.withUnsafeMutableBytes { buffer in
                        pread(descriptor, buffer.baseAddress! + filled, buffer.count - filled, off_t(lower + filled))
                    }
                    if count < 0 && errno == EINTR { continue }
                    if count < 0 { return errno == EDEADLK ? .dataless : .transientFailure }
                    if count == 0 { break }  // the file shrank
                    filled += count
                }
                chunks.append(Array(chunk.prefix(filled)))
            }
            return .chunks(chunks)
        }
    }

    private enum OpenFailure: Error {
        case dataless
        case permanentFailure
        case transientFailure

        var readResult: ReadResult {
            switch self {
            case .dataless: return .dataless
            case .permanentFailure: return .permanentFailure
            case .transientFailure: return .transientFailure
            }
        }
    }

    /// Opens `url` as a regular, local file no larger than `maxBytes` and passes the descriptor
    /// and size to `body`, closing it afterwards. Runs with materialization switched off.
    private static func withOpenFile<T>(
        _ url: URL, maxBytes: Int, otherwise fallback: T,
        stamp: UnsafeMutablePointer<FileStamp?>? = nil,
        _ body: (Result<(Int32, Int), OpenFailure>) -> T
    ) -> T {
        withoutMaterializing(otherwise: fallback) {
            let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else {
                switch errno {
                case ENOENT, ENOTDIR: return body(.failure(.permanentFailure))
                // With materialization off, opening a dataless file fails with EDEADLK.
                case EDEADLK: return body(.failure(.dataless))
                default: return body(.failure(.transientFailure))
                }
            }
            defer { close(descriptor) }

            var info = stat()
            guard fstat(descriptor, &info) == 0 else { return body(.failure(.transientFailure)) }
            if info.st_flags & UInt32(SF_DATALESS) != 0 { return body(.failure(.dataless)) }
            guard info.st_mode & S_IFMT == S_IFREG, maxBytes >= 0 else {
                // A final answer about this exact version: report its stamp.
                stamp?.pointee = FileStamp(info)
                return body(.failure(.permanentFailure))
            }
            let before = FileStamp(info)
            let result = body(.success((descriptor, Int(info.st_size))))
            // Stamp the same descriptor again after reading: an edit during the read yields no
            // stamp (a retry); a failed second check is a transient read failure.
            var after = stat()
            guard fstat(descriptor, &after) == 0 else {
                stamp?.pointee = nil
                return fallback
            }
            stamp?.pointee = FileStamp(after) == before ? before : nil
            return result
        }
    }

    private static func readAll(_ descriptor: Int32, size: Int, maxBytes: Int) -> ReadResult {
        let chunkSize = 256 * 1024
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var evictedWhileReading = false
        let result = accumulate(maxBytes: maxBytes, expectedBytes: size) {
            while true {
                let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, chunkSize) }
                if count < 0 && errno == EINTR { continue }
                if count < 0 {
                    evictedWhileReading = errno == EDEADLK
                    return nil
                }
                return Array(chunk[0..<count])
            }
        }
        // The file became cloud-only mid-read; reading is refused rather than downloading it.
        return evictedWhileReading ? .dataless : result
    }

    public enum Residency: Equatable, Sendable {
        /// The file's data is on this Mac.
        case resident
        /// A cloud-only placeholder; opening or previewing it would start a download.
        case dataless
        /// The file could not be inspected (missing, or no permission).
        case unknown
    }

    /// Whether a file's data is local. `stat` never materializes a file. In the App Sandbox, call it
    /// while holding the file's security scope, or it reports `unknown`.
    public static func residency(of url: URL) -> Residency {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return .unknown }
        return info.st_flags & UInt32(SF_DATALESS) != 0 ? .dataless : .resident
    }

    /// Collects chunks until `next` returns an empty chunk (end of file) or nil (read error),
    /// failing as soon as the total passes `maxBytes`, whatever size the file reported earlier.
    static func accumulate(maxBytes: Int, expectedBytes: Int, next: () -> [UInt8]?) -> ReadResult {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(min(max(expectedBytes, 0), maxBytes))
        while true {
            guard let piece = next() else { return .transientFailure }
            if piece.isEmpty { return .bytes(bytes) }
            if bytes.count + piece.count > maxBytes { return .permanentFailure }
            bytes.append(contentsOf: piece)
        }
    }

    /// Sets and reads the thread's dataless-materialization policy. Replaceable in tests.
    nonisolated(unsafe) static var policy = MaterializationPolicy.system

    struct MaterializationPolicy: @unchecked Sendable {
        var get: () -> Int32
        var set: (Int32) -> Int32

        static let system = MaterializationPolicy(
            get: { getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) },
            set: { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, $0) }
        )
    }

    /// Runs `body` with dataless-file materialization switched off for the current thread and
    /// restores the previous policy afterwards. If the policy cannot be switched off, `body` does not
    /// run and `fallback` is returned, so no file is opened without the protection.
    static func withoutMaterializing<T>(otherwise fallback: T, _ body: () -> T) -> T {
        let previous = policy.get()
        guard policy.set(IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { return fallback }
        defer {
            if previous >= 0, previous != IOPOL_MATERIALIZE_DATALESS_FILES_OFF,
                policy.set(previous) != 0
            {
                NSLog("[FileReader] could not restore the thread's materialization policy")
            }
        }
        return body()
    }
}

/// A deterministic 64-bit file-version token: FNV-1a over the little-endian bytes of the device
/// number, the inode number and the nanosecond part of the modification time. The same file
/// version gives the same token in every launch (unlike Swift's seeded `Hasher`). 0 is reserved
/// for "unknown" (a computed 0 is mapped to 1), and `UInt64.max` marks an index entry whose text
/// is still pending (a computed `UInt64.max` is mapped to `UInt64.max - 1`).
public enum FileVersion {
    public static func token(device: UInt64, inode: UInt64, modificationNanoseconds: UInt64) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for value in [device, inode, modificationNanoseconds] {
            var remaining = value
            for _ in 0..<8 {
                hash ^= remaining & 0xFF
                hash = hash &* 0x0000_0100_0000_01B3
                remaining >>= 8
            }
        }
        return reservingSpecialValues(hash)
    }

    /// Maps the reserved values 0 and `UInt64.max` to their neighbours.
    static func reservingSpecialValues(_ hash: UInt64) -> UInt64 {
        if hash == 0 { return 1 }
        return hash == UInt64.max ? UInt64.max - 1 : hash
    }
}

extension FileReader {
    /// True when `path` (below `root`) no longer exists with exactly this spelling. On a
    /// case-insensitive volume `lstat` still finds "Report.txt" after a rename to "report.txt", so
    /// each component below `root` is compared with the actual directory entries. An unreadable
    /// directory, or any error other than "no such file", counts as present.
    public static func isGone(_ path: String, under root: String) -> Bool {
        var info = stat()
        if lstat(path, &info) != 0 { return errno == ENOENT || errno == ENOTDIR }
        guard var parent = descentStart(path, under: root) else { return false }
        for name in pathComponents(path).dropFirst(pathComponents(root).count) {
            switch rawEntries(of: parent) {
            case .entries(let entries):
                if !entries.contains(name) { return true }
            case .absent:
                return true
            case .unreadable:
                return false
            }
            parent += "/" + String(decoding: name, as: UTF8.self)
        }
        return false
    }

    /// True when `path` below `root` names an existing entry under Swift String equality (Unicode
    /// canonical equivalence), even if no entry has exactly these bytes: after a rename that only
    /// changes normalization, records keyed by String still belong to the live file. A case-only
    /// rename does not match. Every equivalent branch is tried (a normalization-sensitive volume
    /// can hold two equivalent folder names). A folder that cannot be read counts as a match, so
    /// records are kept rather than dropped when the file system cannot be checked; a component
    /// that is missing or no longer a folder does not.
    public static func hasEquivalentSpelling(_ path: String, under root: String) -> Bool {
        hasEquivalentSpelling(path, under: root, listing: { rawEntries(of: $0) })
    }

    /// The same check, reading each directory through `listing` (for example, a cache shared by
    /// several paths in one sweep).
    public static func hasEquivalentSpelling(
        _ path: String, under root: String, listing: (String) -> DirectoryListing
    ) -> Bool {
        guard let start = descentStart(path, under: root) else { return false }
        let names = Array(pathComponents(path).dropFirst(pathComponents(root).count))
        func search(_ parent: String, _ index: Int) -> Bool {
            if index == names.count { return true }
            let name = names[index]
            switch listing(parent) {
            case .absent:
                return false
            case .unreadable:
                return true
            case .entries(let entries):
                let wanted = String(decoding: name, as: UTF8.self)
                // The exact spelling first, then every canonically equivalent one.
                let exact = entries.filter { $0 == name }
                let equivalent = entries.filter { $0 != name && String(decoding: $0, as: UTF8.self) == wanted }
                for match in exact + equivalent
                where search(parent + "/" + String(decoding: match, as: UTF8.self), index + 1) {
                    return true
                }
                return false
            }
        }
        return search(start, 0)
    }

    /// The raw names in one directory, or why they could not be listed.
    public enum DirectoryListing: Sendable {
        case entries([[UInt8]])
        /// Missing, or not a directory (ENOENT, ENOTDIR).
        case absent
        /// Permission, I/O or another error: the entries are unknown.
        case unreadable
    }

    /// Path components split on "/" by bytes. URL parsing and Swift String equality would both
    /// normalize Unicode, and a rename that only changes normalization (NFC vs NFD) is a new name.
    static func pathComponents(_ value: String) -> [[UInt8]] {
        Array(value.utf8).split(separator: UInt8(ascii: "/")).map(Array.init)
    }

    /// `root` without a trailing slash when `path` lies strictly below it, otherwise nil.
    private static func descentStart(_ path: String, under root: String) -> String? {
        let rootParts = pathComponents(root)
        let parts = pathComponents(path)
        guard parts.count > rootParts.count, Array(parts.prefix(rootParts.count)) == rootParts else { return nil }
        return root.hasSuffix("/") ? String(root.dropLast()) : root
    }

    /// The names in a directory exactly as stored (raw `readdir` bytes, no normalization).
    public static func rawEntries(of directory: String) -> DirectoryListing {
        guard let handle = opendir(directory.isEmpty ? "/" : directory) else {
            return errno == ENOENT || errno == ENOTDIR ? .absent : .unreadable
        }
        defer { closedir(handle) }
        let nameOffset = MemoryLayout<dirent>.offset(of: \dirent.d_name)!
        var names: [[UInt8]] = []
        while true {
            errno = 0
            guard let entry = readdir(handle) else { return errno == 0 ? .entries(names) : .unreadable }
            // readdir records are variable length: copy only d_namlen bytes from the name field,
            // never the whole fixed-size d_name tuple, which can extend past the buffer.
            let length = Int(entry.pointee.d_namlen)
            let start = UnsafeRawPointer(entry).advanced(by: nameOffset)
            let name = Array(UnsafeRawBufferPointer(start: start, count: length))
            if name == [0x2E] || name == [0x2E, 0x2E] { continue }
            names.append(name)
        }
    }
}

/// One file version as seen through `stat`/`fstat`: size, whole-second modification time and the
/// `FileVersion` token (device, inode, sub-second modification time).
public struct FileStamp: Equatable, Sendable {
    public let size: Int64
    public let modifiedSeconds: Int64
    public let token: UInt64
    /// False for directories, sockets, FIFOs and devices.
    public let isRegularFile: Bool
    /// A cloud-only placeholder (`SF_DATALESS`). File Provider domains such as iCloud Drive and
    /// OneDrive mark every not-downloaded item this way, so the flag answers "is this file local?"
    /// without the File Provider lookup that `URLResourceValues`' ubiquitous keys make.
    public let isDataless: Bool
    /// Creation (birth) time in whole seconds, nil when the file system reports none (zero).
    public let createdSeconds: Int64?

    init(_ info: stat) {
        isRegularFile = info.st_mode & S_IFMT == S_IFREG
        isDataless = info.st_flags & UInt32(SF_DATALESS) != 0
        let birth = info.st_birthtimespec
        createdSeconds = birth.tv_sec == 0 && birth.tv_nsec == 0 ? nil : Int64(birth.tv_sec)
        size = Int64(info.st_size)
        modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        token = FileVersion.token(
            device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino),
            modificationNanoseconds: UInt64(max(info.st_mtimespec.tv_nsec, 0)))
    }

    /// The stamp of the file at `path` (`stat` never materializes a cloud file), or nil.
    public static func of(path: String) -> FileStamp? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileStamp(info)
    }

    /// True when nothing exists at `path` any more (not even a broken symlink).
    public static func isMissing(path: String) -> Bool {
        if case .missing = lookup(path: path) { return true }
        return false
    }

    public enum Lookup: Equatable, Sendable {
        case stamp(FileStamp)
        /// Nothing exists at the path.
        case missing
        /// The entry exists but cannot be followed (broken symlink, loop, name too long).
        case unopenable
        /// A permission, I/O or other error that may clear later.
        case transientFailure
    }

    /// Looks the path up without materializing it, keeping the reason when `stat` fails.
    public static func lookup(path: String) -> Lookup {
        var info = stat()
        if stat(path, &info) == 0 { return .stamp(FileStamp(info)) }
        let statError = errno
        var linkInfo = stat()
        if lstat(path, &linkInfo) != 0 {
            switch errno {
            case ENOENT, ENOTDIR: return .missing
            // A loop in a parent component or an over-long path stays that way.
            case ELOOP, ENAMETOOLONG: return .unopenable
            default: return .transientFailure
            }
        }
        // Not a symlink: the entry was replaced between the two calls, and lstat describes it.
        guard (linkInfo.st_mode & S_IFMT) == S_IFLNK else { return .stamp(FileStamp(linkInfo)) }
        // A symlink whose target cannot be reached: missing, a loop, or outside the folders the
        // sandbox grants (EPERM/EACCES). Retrying does not help until the link changes, so it is
        // settled by name. Only an I/O-style error is worth another try.
        switch statError {
        case EIO, EINTR, EAGAIN, ETIMEDOUT, EDEADLK: return .transientFailure
        default: return .unopenable
        }
    }
}
