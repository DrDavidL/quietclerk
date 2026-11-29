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
        withoutMaterializing(otherwise: .transientFailure) {
            let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else {
                return errno == ENOENT || errno == ENOTDIR ? .permanentFailure : .transientFailure
            }
            defer { close(descriptor) }

            var info = stat()
            guard fstat(descriptor, &info) == 0 else { return .transientFailure }
            if info.st_flags & UInt32(SF_DATALESS) != 0 { return .dataless }
            guard info.st_mode & S_IFMT == S_IFREG else { return .permanentFailure }
            guard info.st_size <= maxBytes else { return .permanentFailure }

            let chunkSize = 256 * 1024
            var chunk = [UInt8](repeating: 0, count: chunkSize)
            return accumulate(maxBytes: maxBytes, expectedBytes: Int(info.st_size)) {
                while true {
                    let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, chunkSize) }
                    if count < 0 && errno == EINTR { continue }
                    if count < 0 { return nil }
                    return Array(chunk[0..<count])
                }
            }
        }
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
