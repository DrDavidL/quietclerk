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
        withOpenFile(url, maxBytes: maxBytes, otherwise: RangesResult.transientFailure) { opened in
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
                return body(.failure(.permanentFailure))
            }
            return body(.success((descriptor, Int(info.st_size))))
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
