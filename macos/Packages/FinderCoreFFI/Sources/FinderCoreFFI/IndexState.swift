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
    private var resolvedPendingCommit: Set<String> = []

    public init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
            let stored = try? JSONDecoder().decode([String].self, from: data)
        {
            paths = Set(stored)
        } else {
            paths = []
        }
    }

    public func contains(_ path: String) -> Bool { paths.contains(path) }

    /// Adds `path` and saves the ledger before returning. Throws if it could not be saved; the
    /// caller must then not commit a name-only entry for this path.
    public func add(_ path: String) throws {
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
        let remaining = paths.subtracting(resolvedPendingCommit)
        try save(remaining)
        paths = remaining
        resolvedPendingCommit.removeAll()
    }

    /// Call when a commit failed or a run was abandoned: resolved entries stay for the next pass.
    public func discardPendingResolutions() {
        resolvedPendingCommit.removeAll()
    }

    public func removeAll() throws {
        try save([])
        paths.removeAll()
        resolvedPendingCommit.removeAll()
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
        public let extractionVersion: Int
    }

    public let fileURL: URL
    public let extractionVersion: Int
    public private(set) var entries: [String: Entry]

    /// Loads saved entries, dropping those recorded by a different extractor version.
    public init(fileURL: URL, extractionVersion: Int) {
        self.fileURL = fileURL
        self.extractionVersion = extractionVersion
        var loaded: [String: Entry] = [:]
        var dropped = false
        if let data = try? Data(contentsOf: fileURL),
            let stored = try? JSONDecoder().decode([Entry].self, from: data)
        {
            for entry in stored {
                if entry.extractionVersion == extractionVersion {
                    loaded[entry.path] = entry
                } else {
                    dropped = true
                }
            }
        }
        entries = loaded
        if dropped { try? save() }
    }

    public var count: Int { entries.count }

    /// True when this exact version of the file (same mtime and size) failed before.
    public func isQuarantined(path: String, mtime: Int64, size: UInt64) -> Bool {
        guard let entry = entries[path] else { return false }
        return entry.mtime == mtime && entry.size == size
    }

    public func add(path: String, mtime: Int64, size: UInt64) throws {
        entries[path] = Entry(path: path, mtime: mtime, size: size, extractionVersion: extractionVersion)
        try save()
    }

    public func remove(path: String) throws {
        guard entries.removeValue(forKey: path) != nil else { return }
        try save()
    }

    /// Clears every entry and returns their paths (for the Settings "Retry" action).
    @discardableResult
    public func removeAll() throws -> [String] {
        let paths = Array(entries.keys)
        entries.removeAll()
        try save()
        return paths
    }

    private func save() throws {
        let data = try JSONEncoder().encode(entries.values.sorted { $0.path < $1.path })
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }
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
    public var helperUnavailable = false
    public var cancelled = false

    public init() {}

    /// True only when every root was opened and walked to the end, nothing failed to write or
    /// commit, no retry could not be saved, and the extraction helper was available throughout.
    public var isComplete: Bool {
        !cancelled && !roots.isEmpty && writeFailures == 0 && commitFailures == 0
            && ledgerFailures == 0 && !helperUnavailable
            && roots.allSatisfy { $0.accessible && $0.traversalComplete }
    }

    /// The first folder that kept the pass from completing, for the status line.
    public var blockingRoot: String? {
        roots.first { !$0.accessible || !$0.traversalComplete }?.path
    }
}
