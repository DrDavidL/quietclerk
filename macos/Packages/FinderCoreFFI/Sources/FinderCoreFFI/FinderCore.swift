import FinderCoreShims
import Foundation

public enum FinderCore {
    public enum Scope: Int32 {
        case name = 0
        case content = 1
        case both = 2
    }

    public struct Hit: Sendable, Equatable {
        public let path: String
        public let name: String
        public let mtime: Int64
        public let size: UInt64
        public let score: Float

        public init(path: String, name: String, mtime: Int64, size: UInt64, score: Float) {
            self.path = path
            self.name = name
            self.mtime = mtime
            self.size = size
            self.score = score
        }
    }

    @discardableResult
    public static func initIndex(at path: String) -> Bool {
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

        public init(
            path: String, name: String, ext: String?, modifiedAt: Int64, size: UInt64, inode: UInt64, dev: UInt64,
            changeToken: UInt64 = 0
        ) {
            self.changeToken = changeToken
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
                        change_token: meta.changeToken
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
                        change_token: meta.changeToken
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

    @discardableResult
    public static func commitAndRefresh() -> Bool {
        fc_commit_and_refresh()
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
        sortByModifiedDescending: Bool = true
    ) -> Result<[Hit], SearchError> {
        if let roots, roots.isEmpty { return .success([]) }
        // A NUL would end the C string early ("/\0Work" would reach Rust as "/") and widen the filter.
        if let roots, roots.contains(where: { $0.contains("\u{0}") }) { return .failure(.failed) }
        var termBuffer: [CChar] = Array(term.utf8CString)
        var globBuffer: [CChar]? = glob.map { Array($0.utf8CString) }
        let rootBuffers: [[CChar]] = (roots ?? []).map { Array($0.utf8CString) }

        return withCStringArray(rootBuffers) { rootPointers in
            termBuffer.withUnsafeMutableBufferPointer { termPointer in
                let qPtr = termPointer.baseAddress
                return withOptionalCStringBuffer(&globBuffer) { globPtr in
                    rootPointers.withUnsafeBufferPointer { rootArray in
                        var query = FCQuery(
                            q: qPtr,
                            glob: globPtr,
                            scope: scope.rawValue,
                            limit: limit,
                            roots: rootArray.isEmpty ? nil : rootArray.baseAddress,
                            roots_count: Int32(rootArray.count)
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
                            return Hit(path: path, name: name, mtime: raw.mtime, size: raw.size, score: raw.score)
                        }

                        if sortByModifiedDescending {
                            return .success(hits.sorted { $0.mtime > $1.mtime })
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
    var copies = strings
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
