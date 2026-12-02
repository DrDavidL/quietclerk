import Foundation

/// The places a folder watcher reported as changed and not yet indexed.
///
/// Entries leave only through `complete(_:)`, called after a pass that covered them committed, so
/// a pass that fails, is cancelled or is superseded leaves its work in place for the next one. An
/// entry recorded again after a pass took it stays: that pass may have read it before the change.
/// Paths are byte keys, so canonically equivalent Unicode spellings of different names stay
/// distinct (Swift `String` equality would merge them).
public struct ChangeLedger: Sendable {
    public enum Kind: Sendable, Equatable {
        /// A file (or other entry) that may have been created, changed or removed.
        case file
        /// A folder to list again with everything inside it.
        case tree
    }

    private struct Entry: Sendable {
        var kind: Kind
        var sequence: UInt64
    }

    public struct Ticket: Sendable, Equatable {
        /// Files to check, excluding those inside a listed tree.
        public let files: [String]
        /// Trees to list, excluding those inside another listed tree.
        public let trees: [String]
        /// True when the whole of every saved folder must be listed again.
        public let rescanOwed: Bool
        /// The ledger's sequence when the ticket was taken.
        public let sequence: UInt64
        fileprivate let taken: [[UInt8]: UInt64]
    }

    private var entries: [[UInt8]: Entry] = [:]
    /// Increases with every record; identifies what a pass has seen.
    public private(set) var sequence: UInt64 = 0
    /// The sequence of the latest loss event, while a full listing is owed.
    public private(set) var rescanOwedSince: UInt64?

    public init() {}

    public var isEmpty: Bool { entries.isEmpty && rescanOwedSince == nil }

    public mutating func record(_ path: String, kind: Kind) {
        sequence += 1
        let key = Array(path.utf8)
        // A file event never downgrades a pending tree.
        let merged: Kind = entries[key]?.kind == .tree ? .tree : kind
        entries[key] = Entry(kind: merged, sequence: sequence)
    }

    /// Events were lost (or a change can't be placed): every saved folder must be listed again.
    public mutating func recordRescanAll() {
        sequence += 1
        rescanOwedSince = sequence
    }

    /// Drops entries `keep` rejects, such as paths no longer inside any saved folder. A tree that
    /// `keep` rejects but that contains saved folders (`covered(path)` non-empty) is replaced by
    /// trees for those folders, keeping its sequence.
    public mutating func retain(where keep: (String) -> Bool, covered: (String) -> [String] = { _ in [] }) {
        var kept: [[UInt8]: Entry] = [:]
        for (key, entry) in entries {
            let path = String(decoding: key, as: UTF8.self)
            if keep(path) {
                kept[key] = max(entry, kept[key])
            } else if entry.kind == .tree {
                for folder in covered(path) {
                    let folderKey = Array(folder.utf8)
                    kept[folderKey] = max(Entry(kind: .tree, sequence: entry.sequence), kept[folderKey])
                }
            }
        }
        entries = kept
    }

    /// The later of two entries for one path; a tree wins over a file.
    private func max(_ entry: Entry, _ other: Entry?) -> Entry {
        guard let other else { return entry }
        return Entry(
            kind: entry.kind == .tree || other.kind == .tree ? .tree : .file,
            sequence: Swift.max(entry.sequence, other.sequence))
    }

    /// The current work, or nil when there is none. The entries stay until `complete(_:)`.
    public func take() -> Ticket? {
        guard !isEmpty else { return nil }
        let treeKeys = entries.filter { $0.value.kind == .tree }.map(\.key)
        func insideOtherTree(_ key: [UInt8]) -> Bool {
            treeKeys.contains { $0 != key && Self.isComponentPrefix($0, of: key) }
        }
        var files: [String] = []
        var trees: [String] = []
        for (key, entry) in entries where !insideOtherTree(key) {
            let path = String(decoding: key, as: UTF8.self)
            if entry.kind == .tree { trees.append(path) } else { files.append(path) }
        }
        return Ticket(
            files: files.sorted(), trees: trees.sorted(), rescanOwed: rescanOwedSince != nil,
            sequence: sequence, taken: entries.mapValues(\.sequence))
    }

    /// A pass covering `ticket` committed: its entries leave, except those recorded again since.
    /// The owed full listing is not cleared here; only a complete full run clears it.
    public mutating func complete(_ ticket: Ticket) {
        for (key, seen) in ticket.taken where entries[key]?.sequence == seen {
            entries[key] = nil
        }
    }

    /// A complete full run that started listing when the ledger was at `sequence` covered every
    /// change recorded up to then: those entries and an owed listing recorded by then leave.
    /// Anything recorded later stays.
    public mutating func fullRunCompleted(startedAt sequence: UInt64) {
        if let owed = rescanOwedSince, owed <= sequence { rescanOwedSince = nil }
        entries = entries.filter { $0.value.sequence > sequence }
    }

    /// Forgets everything, as when the index is erased and rebuilt.
    public mutating func removeAll() {
        entries.removeAll()
        rescanOwedSince = nil
    }

    static func isComponentPrefix(_ prefix: [UInt8], of path: [UInt8]) -> Bool {
        WatchedPaths.isComponentPrefix(prefix, of: path)
    }
}
