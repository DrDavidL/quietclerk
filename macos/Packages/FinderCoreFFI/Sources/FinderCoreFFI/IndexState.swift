import Foundation

/// Paths whose text could not be read yet (cloud-only, a transient read error, or the extraction
/// helper being unavailable). They are indexed by name, and each pass tries their text again.
///
/// An entry is saved before its name-only write can be committed, and is removed only after the
/// write that replaces it has been committed, so a crash or failed commit never loses a retry.
/// Not thread-safe: the index coordinator uses it under its index lock.
public final class RetryLedger: @unchecked Sendable {
    public let fileURL: URL
    public private(set) var paths: Set<String>
    /// True when a saved ledger exists but could not be read. The ledger then refuses to save
    /// (so the unreadable file is never overwritten with a partial list) until `removeAll()`;
    /// the caller should rebuild the index, because which name-only entries need their text is
    /// unknown.
    public private(set) var loadFailed = false
    private var resolvedPendingCommit: Set<String> = []

    public struct UnreadableLedger: Error {}

    public init(fileURL: URL) {
        self.fileURL = fileURL
        switch readSavedFile(fileURL, as: [String].self) {
        case .missing:
            paths = []
        case .loaded(let stored):
            paths = Set(stored)
        case .unreadable:
            paths = []
            loadFailed = true
        }
    }

    public func contains(_ path: String) -> Bool { paths.contains(path) }

    /// Adds `path` and saves the ledger before returning. Throws if it could not be saved; the
    /// caller must then not commit a name-only entry for this path.
    public func add(_ path: String) throws {
        if loadFailed { throw UnreadableLedger() }
        guard !paths.contains(path) else {
            resolvedPendingCommit.remove(path)
            return
        }
        paths.insert(path)
        do {
            try save()
        } catch {
            paths.remove(path)
            throw error
        }
    }

    /// Marks `path` as resolved by a write that has not been committed yet.
    public func markResolved(_ path: String) {
        if paths.contains(path) { resolvedPendingCommit.insert(path) }
    }

    /// Call after a successful index commit: drops the resolved entries and saves.
    public func commitResolved() throws {
        guard !resolvedPendingCommit.isEmpty else { return }
        if loadFailed { throw UnreadableLedger() }
        let remaining = paths.subtracting(resolvedPendingCommit)
        try save(remaining)
        paths = remaining
        resolvedPendingCommit.removeAll()
    }

    /// Call when a commit failed or a run was abandoned: resolved entries stay for the next pass.
    public func discardPendingResolutions() {
        resolvedPendingCommit.removeAll()
    }

    /// Empties the ledger (also clearing `loadFailed`). Call only when the index is rebuilt.
    public func removeAll() throws {
        try save([])
        paths.removeAll()
        resolvedPendingCommit.removeAll()
        loadFailed = false
    }

    private func save(_ snapshot: Set<String>? = nil) throws {
        let data = try JSONEncoder().encode((snapshot ?? paths).sorted())
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }
}

/// Documents whose parse crashed, hung or was killed in the extraction helper. They are indexed by
/// name only until the file changes (different mtime or size) or the extractor version changes.
/// Not thread-safe: used under the index lock.
public final class Quarantine: @unchecked Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        public let path: String
        public let mtime: Int64
        public let size: UInt64
        /// The file-version token (see `FileVersion.token`).
        public let changeToken: UInt64
        public let extractionVersion: Int

        init(path: String, mtime: Int64, size: UInt64, changeToken: UInt64, extractionVersion: Int) {
            self.path = path
            self.mtime = mtime
            self.size = size
            self.changeToken = changeToken
            self.extractionVersion = extractionVersion
        }

        // Entries saved before change tokens existed decode with 0, so the version filter (not a
        // decoding error) decides what happens to them.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            path = try container.decode(String.self, forKey: .path)
            mtime = try container.decode(Int64.self, forKey: .mtime)
            size = try container.decode(UInt64.self, forKey: .size)
            changeToken = try container.decodeIfPresent(UInt64.self, forKey: .changeToken) ?? 0
            extractionVersion = try container.decode(Int.self, forKey: .extractionVersion)
        }
    }

    public let fileURL: URL
    public let extractionVersion: Int
    public private(set) var entries: [String: Entry]
    /// True when a saved quarantine exists but could not be read. Changes then fail (so the file
    /// is never overwritten with a partial list) until `reset()`.
    public private(set) var loadFailed = false

    public struct UnreadableQuarantine: Error {}

    /// Loads saved entries, dropping those recorded by a different extractor version.
    public init(fileURL: URL, extractionVersion: Int) {
        self.fileURL = fileURL
        self.extractionVersion = extractionVersion
        var loaded: [String: Entry] = [:]
        var dropped = false
        switch readSavedFile(fileURL, as: [Entry].self) {
        case .missing:
            break
        case .unreadable:
            loadFailed = true
        case .loaded(let stored):
            for entry in stored {
                if entry.extractionVersion == extractionVersion {
                    loaded[entry.path] = entry
                } else {
                    dropped = true
                }
            }
        }
        entries = loaded
        if dropped && !loadFailed { try? save(loaded) }
    }

    public var count: Int { entries.count }

    /// True when this exact version of the file (same mtime, size and change token) is recorded.
    public func isQuarantined(path: String, mtime: Int64, size: UInt64, changeToken: UInt64 = 0) -> Bool {
        guard let entry = entries[path] else { return false }
        return entry.mtime == mtime && entry.size == size && entry.changeToken == changeToken
    }

    // Each change is saved first and applied in memory only if the save succeeded, so a failed
    // save leaves memory and disk in agreement.

    public func add(path: String, mtime: Int64, size: UInt64, changeToken: UInt64 = 0) throws {
        var proposed = entries
        proposed[path] = Entry(
            path: path, mtime: mtime, size: size, changeToken: changeToken, extractionVersion: extractionVersion)
        try save(proposed)
        entries = proposed
    }

    /// Empties the quarantine, also when the saved file was unreadable. Call when the index is rebuilt.
    public func reset() throws {
        let wasUnreadable = loadFailed
        loadFailed = false
        do {
            try save([:])
        } catch {
            loadFailed = wasUnreadable
            throw error
        }
        entries = [:]
    }

    public func remove(path: String) throws {
        if loadFailed { throw UnreadableQuarantine() }
        guard entries[path] != nil else { return }
        try remove(paths: [path])
    }

    /// Removes the given paths (for the Settings "Retry" action, after their retries are saved).
    public func remove(paths: [String]) throws {
        if loadFailed { throw UnreadableQuarantine() }
        var proposed = entries
        for path in paths { proposed.removeValue(forKey: path) }
        guard proposed.count != entries.count else { return }
        try save(proposed)
        entries = proposed
    }

    private func save(_ snapshot: [String: Entry]? = nil) throws {
        if loadFailed { throw UnreadableQuarantine() }
        let data = try JSONEncoder().encode((snapshot ?? entries).values.sorted { $0.path < $1.path })
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }
}

private enum SavedFile<T> {
    case missing
    case loaded(T)
    case unreadable
}

/// Reads a saved JSON file. Only a read that reports the file does not exist counts as missing;
/// any other read or decode error is `unreadable`, so callers never mistake a temporarily
/// inaccessible file for an empty one.
private func readSavedFile<T: Decodable>(_ url: URL, as type: T.Type) -> SavedFile<T> {
    let data: Data
    do {
        data = try Data(contentsOf: url)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        return .missing
    } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
        return .missing
    } catch {
        return .unreadable
    }
    guard let decoded = try? JSONDecoder().decode(T.self, from: data) else { return .unreadable }
    return .loaded(decoded)
}

/// What one indexing pass achieved, used to decide whether a backfill is finished.
public struct IndexRunSummary: Equatable, Sendable {
    public struct RootOutcome: Equatable, Sendable {
        public let path: String
        public let accessible: Bool
        public let traversalComplete: Bool

        public init(path: String, accessible: Bool, traversalComplete: Bool) {
            self.path = path
            self.accessible = accessible
            self.traversalComplete = traversalComplete
        }
    }

    public var roots: [RootOutcome] = []
    public var writeFailures = 0
    public var commitFailures = 0
    public var ledgerFailures = 0
    /// Files that could not be read for a reason other than being cloud-only (permissions, I/O).
    public var readFailures = 0
    public var helperUnavailable = false
    public var cancelled = false

    public init() {}

    /// True only when every root was opened and walked to the end, nothing failed to write or
    /// commit, no retry could not be saved, and the extraction helper was available throughout.
    public var isComplete: Bool {
        !cancelled && !roots.isEmpty && writeFailures == 0 && commitFailures == 0
            && ledgerFailures == 0 && readFailures == 0 && !helperUnavailable
            && roots.allSatisfy { $0.accessible && $0.traversalComplete }
    }

    /// True when every root was opened and walked to the end and every write committed. Files
    /// that couldn't be read are not counted against it: they are in the retry ledger. This is
    /// what a folder watcher needs to know that the pass saw every change made before it began.
    public var listedEverything: Bool {
        !cancelled && !roots.isEmpty && writeFailures == 0 && commitFailures == 0 && ledgerFailures == 0
            && roots.allSatisfy { $0.accessible && $0.traversalComplete }
    }

    /// The first folder that kept the pass from completing, for the status line.
    public var blockingRoot: String? {
        roots.first { !$0.accessible || !$0.traversalComplete }?.path
    }
}
