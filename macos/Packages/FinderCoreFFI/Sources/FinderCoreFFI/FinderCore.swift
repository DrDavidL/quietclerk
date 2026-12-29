import FinderCoreShims
import Foundation

public enum FinderCore {
    public enum Scope: Int32 {
        case name = 0
        case content = 1
        case both = 2
    }

    /// How results are ranked. Date sorts rank every match by that date, newest first and unknown
    /// dates last, before the limit applies; they compute no relevance score (hits carry 0).
    public enum Sort: Int32, Sendable {
        case relevance = 0
        case modified = 1
        case created = 2
        case added = 3
    }

    public struct Hit: Sendable, Equatable {
        public let path: String
        public let name: String
        public let mtime: Int64
        public let size: UInt64
        public let score: Float
        /// Creation date and Date Added (seconds since 1970), nil when unknown.
        public let created: Int64?
        public let added: Int64?
        /// Finder's last-opened date; not stored in the index, filled in by the caller.
        public var lastOpened: Int64?

        public init(
            path: String, name: String, mtime: Int64, size: UInt64, score: Float,
            created: Int64? = nil, added: Int64? = nil, lastOpened: Int64? = nil
        ) {
            self.path = path
            self.name = name
            self.mtime = mtime
            self.size = size
            self.score = score
            self.created = created
            self.added = added
            self.lastOpened = lastOpened
        }
    }

    /// Wire value for an unknown date (`FC_DATE_UNKNOWN` in finder_core.h).
    static let unknownDate = Int64.min
    /// Struct layout this wrapper was written for (`FC_ABI_VERSION` in finder_core.h).
    static let abiVersion: UInt32 = 3

    static func dateToFFI(_ value: Int64?) -> Int64 { value ?? unknownDate }
    static func dateFromFFI(_ value: Int64) -> Int64? { value == unknownDate ? nil : value }

    /// True when the loaded library's struct layout is this wrapper's. Every call that passes a
    /// struct checks it, so a stale library is never handed structs it would misread.
    static let layoutMatches = fc_abi_version() == abiVersion

    @discardableResult
    public static func initIndex(at path: String) -> Bool {
        guard layoutMatches else { return false }
        return path.withCString { pointer in
            fc_init_index(pointer)
        }
    }

    public static func close() {
        fc_close_index()
    }

    public struct FileMeta {
        public let path: String
        public let name: String
        public let ext: String?
        public let modifiedAt: Int64
        public let size: UInt64
        public let inode: UInt64
        public let dev: UInt64

        /// Opaque file-version token (0 when unknown): compared on reindex so same-second edits
        /// and replacements are noticed. Not part of the identity.
        public let changeToken: UInt64
        /// Creation date and Date Added (seconds since 1970), nil when unknown. Stored for sorting;
        /// not part of the identity or the reindex check.
        public let createdAt: Int64?
        public let addedAt: Int64?

        public init(
            path: String, name: String, ext: String?, modifiedAt: Int64, size: UInt64, inode: UInt64, dev: UInt64,
            changeToken: UInt64 = 0, createdAt: Int64? = nil, addedAt: Int64? = nil
        ) {
            self.changeToken = changeToken
            self.createdAt = createdAt
            self.addedAt = addedAt
            self.path = path
            self.name = name
            self.ext = ext
            self.modifiedAt = modifiedAt
            self.size = size
            self.inode = inode
            self.dev = dev
        }
    }

    public static func shouldReindex(meta: FileMeta) -> Bool {
        // Without a usable library nothing can be written either; "reindex" keeps the file pending.
        guard layoutMatches else { return true }
        var should = true

        meta.path.withCString { pathPtr in
            meta.name.withCString { namePtr in
                let extCString = meta.ext.map { Array($0.utf8CString) }
                var extBuffer = extCString

                should = withOptionalCStringBuffer(&extBuffer) { extPtr in
                    var cMeta = FCFileMeta(
                        path: pathPtr,
                        name: namePtr,
                        ext: extPtr,
                        mtime: meta.modifiedAt,
                        size: meta.size,
                        inode: meta.inode,
                        dev: meta.dev,
                        change_token: meta.changeToken,
                        created: dateToFFI(meta.createdAt),
                        added: dateToFFI(meta.addedAt)
                    )

                    return fc_should_reindex(&cMeta)
                }
            }
        }

        return should
    }

    @discardableResult
    public static func addOrUpdate(meta: FileMeta, content: String?) -> Bool {
        write(meta: meta, content: content, forced: false)
    }

    /// Rewrites the document even when its stored metadata matches, replacing a name-only entry
    /// once the file's text could be read.
    @discardableResult
    public static func addOrUpdateForced(meta: FileMeta, content: String?) -> Bool {
        write(meta: meta, content: content, forced: true)
    }

    private static func write(meta: FileMeta, content: String?, forced: Bool) -> Bool {
        guard layoutMatches else { return false }
        let call = forced ? fc_add_or_update_forced : fc_add_or_update
        var success = false

        meta.path.withCString { pathPtr in
            meta.name.withCString { namePtr in
                let extCString = meta.ext.map { Array($0.utf8CString) }
                var extBuffer = extCString

                success = withOptionalCStringBuffer(&extBuffer) { extPtr in
                    var cMeta = FCFileMeta(
                        path: pathPtr,
                        name: namePtr,
                        ext: extPtr,
                        mtime: meta.modifiedAt,
                        size: meta.size,
                        inode: meta.inode,
                        dev: meta.dev,
                        change_token: meta.changeToken,
                        created: dateToFFI(meta.createdAt),
                        added: dateToFFI(meta.addedAt)
                    )

                    if let content {
                        // The C interface reads up to the first NUL; keep the rest searchable.
                        let safe = content.contains("\u{0}") ? content.replacingOccurrences(of: "\u{0}", with: " ") : content
                        var contentBuffer = Array(safe.utf8CString)
                        return contentBuffer.withUnsafeMutableBufferPointer { pointer in
                            call(&cMeta, pointer.baseAddress)
                        }
                    } else {
                        return call(&cMeta, nil)
                    }
                }
            }
        }

        return success
    }

    /// Stages a name-only document marked "text pending" when the index has no committed document
    /// for this file; an existing document is left alone. Returns whether one was staged, or nil
    /// on error. The text pass always rewrites a pending document (`shouldReindex` is true).
    public static func addNameIfAbsent(meta: FileMeta) -> Bool? {
        guard layoutMatches else { return nil }
        var ok = false
        var added = false
        meta.path.withCString { pathPtr in
            meta.name.withCString { namePtr in
                var extBuffer = meta.ext.map { Array($0.utf8CString) }
                ok = withOptionalCStringBuffer(&extBuffer) { extPtr in
                    var cMeta = FCFileMeta(
                        path: pathPtr,
                        name: namePtr,
                        ext: extPtr,
                        mtime: meta.modifiedAt,
                        size: meta.size,
                        inode: meta.inode,
                        dev: meta.dev,
                        change_token: meta.changeToken,
                        created: dateToFFI(meta.createdAt),
                        added: dateToFFI(meta.addedAt)
                    )
                    return fc_add_name_if_absent(&cMeta, &added)
                }
            }
        }
        return ok ? added : nil
    }

    @discardableResult
    public static func commitAndRefresh() -> Bool {
        fc_commit_and_refresh()
    }

    /// Discards every add and delete staged since the last commit.
    @discardableResult
    public static func rollback() -> Bool {
        guard layoutMatches else { return false }
        return fc_rollback()
    }

    /// Paths of indexed documents at or below `root`, or nil if the index could not be read.
    public static func indexedPaths(under root: String) -> [String]? {
        guard !root.contains("\u{0}") else { return nil }
        var list = root.withCString { fc_indexed_paths_under($0) }
        defer { fc_free_path_list(&list) }
        if list.failed { return nil }
        guard list.count > 0, let base = list.paths else { return [] }
        return UnsafeBufferPointer(start: base, count: Int(list.count)).compactMap { pointer in
            pointer.map { String(cString: $0) }
        }
    }

    /// Removes the document for `path`; takes effect at the next commit.
    @discardableResult
    public static func removePath(_ path: String) -> Bool {
        guard !path.contains("\u{0}") else { return false }
        return path.withCString { fc_remove_path($0) }
    }

    public enum SearchError: Error, Equatable {
        /// The index rejected the query or was not open; distinct from finding nothing.
        case failed
    }

    /// Searches the index. `roots` limits results to those folders inside the query, before the
    /// limit applies; `nil` means no folder filter, and an empty array finds nothing without
    /// calling the index.
    public static func search(
        _ term: String,
        scope: Scope = .both,
        glob: String? = nil,
        roots: [String]? = nil,
        limit: Int32 = 50,
        sort: Sort = .relevance,
        ascending: Bool = false,
        extensions: [String] = []
    ) -> Result<[Hit], SearchError> {
        guard layoutMatches else { return .failure(.failed) }
        if let roots, roots.isEmpty { return .success([]) }
        // A NUL would end the C string early ("/\0Work" would reach Rust as "/") and widen the filter.
        if let roots, roots.contains(where: { $0.contains("\u{0}") }) { return .failure(.failed) }
        // The same for a file type, and for words, which would shrink to "every file of these types".
        if extensions.contains(where: { $0.contains("\u{0}") }) || term.contains("\u{0}") { return .failure(.failed) }
        var termBuffer: [CChar] = Array(term.utf8CString)
        var globBuffer: [CChar]? = glob.map { Array($0.utf8CString) }
        let rootBuffers: [[CChar]] = (roots ?? []).map { Array($0.utf8CString) }

        let extensionBuffers: [[CChar]] = extensions.map { Array($0.utf8CString) }

        // One array of C strings: the folders, then the file types.
        return withCStringArray(rootBuffers + extensionBuffers) { pointers in
            termBuffer.withUnsafeMutableBufferPointer { termPointer in
                let qPtr = termPointer.baseAddress
                return withOptionalCStringBuffer(&globBuffer) { globPtr in
                    pointers.withUnsafeBufferPointer { strings in
                        var query = FCQuery(
                            q: qPtr,
                            glob: globPtr,
                            scope: scope.rawValue,
                            limit: limit,
                            roots: rootBuffers.isEmpty ? nil : strings.baseAddress,
                            roots_count: Int32(rootBuffers.count),
                            sort: sort.rawValue,
                            ascending: ascending ? 1 : 0,
                            exts: extensionBuffers.isEmpty ? nil : strings.baseAddress.map { $0 + rootBuffers.count },
                            exts_count: Int32(extensionBuffers.count)
                        )

                        var results = fc_search(&query)
                        defer { fc_free_results(&results) }

                        if results.failed { return .failure(.failed) }
                        guard results.count > 0, let base = results.hits else {
                            return .success([])
                        }

                        let buffer = UnsafeBufferPointer(start: base, count: Int(results.count))
                        let hits = buffer.compactMap { raw -> Hit? in
                            guard let pathPtr = raw.path, let namePtr = raw.name else {
                                return nil
                            }
                            let path = String(cString: pathPtr)
                            let name = String(cString: namePtr)
                            return Hit(
                                path: path, name: name, mtime: raw.mtime, size: raw.size, score: raw.score,
                                created: dateFromFFI(raw.created), added: dateFromFFI(raw.added))
                        }
                        return .success(hits)
                    }
                }
            }
        }
    }
}

/// Keeps C copies of `strings` alive for the duration of `body`.
private func withCStringArray<R>(
    _ strings: [[CChar]], _ body: ([UnsafePointer<CChar>?]) -> R
) -> R {
    let copies = strings
    var pointers: [UnsafePointer<CChar>?] = []
    func recurse(_ index: Int) -> R {
        if index == copies.count { return body(pointers) }
        return copies[index].withUnsafeBufferPointer { buffer in
            pointers.append(buffer.baseAddress)
            return recurse(index + 1)
        }
    }
    return recurse(0)
}

private func withOptionalCStringBuffer<R>(
    _ buffer: inout [CChar]?,
    _ body: (UnsafeMutablePointer<CChar>?) -> R
) -> R {
    if var existing = buffer {
        let result = existing.withUnsafeMutableBufferPointer { pointer in
            body(pointer.baseAddress)
        }
        buffer = existing
        return result
    }
    return body(nil)
}
