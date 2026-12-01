import Foundation

/// Maps file-system event paths onto saved folders.
///
/// FSEvents reports real paths (symlinks resolved, so `/var/…` arrives as `/private/var/…`),
/// while the index stores paths as listed from the saved folder's URL. Each folder keeps both
/// forms; an event under either is rewritten onto the listed form. Paths compare by bytes and by
/// whole components, so `/Work` never matches `/WorkArchive`, and canonically equivalent Unicode
/// spellings of different names stay different.
public struct WatchedPaths: Sendable {
    public struct Root: Sendable, Equatable {
        /// The folder's path as the index lists it.
        public let listed: String
        /// The same folder with symlinks resolved, as FSEvents reports it.
        public let resolved: String

        public init(listed: String, resolved: String) {
            self.listed = Self.trimmed(listed)
            self.resolved = Self.trimmed(resolved)
        }

        static func trimmed(_ path: String) -> String {
            var bytes = Array(path.utf8)
            while bytes.count > 1, bytes.last == UInt8(ascii: "/") { bytes.removeLast() }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    public struct Match: Sendable, Equatable {
        /// The saved folder, in its listed form.
        public let root: String
        /// The event's path rewritten onto the listed form.
        public let path: String
    }

    public let roots: [Root]

    public init(roots: [Root]) {
        self.roots = roots
    }

    /// The saved folder `eventPath` belongs to (the deepest one, for nested folders) and the path
    /// in its listed form; nil when it is outside every saved folder. A folder matches byte for
    /// byte, or else by canonical equivalence of its own components; the deepest match wins, and
    /// at equal depth a byte-exact one. The part below the folder is kept exactly as reported.
    public func map(eventPath: String) -> Match? {
        let event = Array(Root.trimmed(eventPath).utf8)
        let eventComponents = event.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: true)
        var best: (root: Root, depth: Int, exact: Bool)?
        for root in roots {
            for prefix in [root.listed, root.resolved] {
                let bytes = Array(prefix.utf8)
                let components = bytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: true)
                let exact = Self.isComponentPrefix(bytes, of: event)
                let equivalent = exact || (components.count <= eventComponents.count
                    && zip(components, eventComponents).allSatisfy {
                        String(decoding: $0, as: UTF8.self) == String(decoding: $1, as: UTF8.self)
                    })
                guard equivalent else { continue }
                if let current = best,
                   current.depth > components.count || (current.depth == components.count && (current.exact || !exact)) {
                    continue
                }
                best = (root, components.count, exact)
            }
        }
        guard let best else { return nil }
        let below = eventComponents.dropFirst(best.depth).map { String(decoding: $0, as: UTF8.self) }
        let path = below.isEmpty ? best.root.listed : best.root.listed + "/" + below.joined(separator: "/")
        return Match(root: best.root.listed, path: path)
    }

    /// Every saved folder `eventPath` is inside, each with the path in that folder's listed
    /// form, deepest first and each resulting path once. Overlapping saved folders listed under
    /// different spellings (`/var/…` and `/private/var/…`) index the same file under each, so an
    /// event must reach every one of them.
    public func mapAll(eventPath: String) -> [Match] {
        var matches: [(Match, Int)] = []
        var seen = Set<[UInt8]>()
        for root in roots {
            guard let match = WatchedPaths(roots: [root]).map(eventPath: eventPath),
                  seen.insert(Array(match.path.utf8)).inserted else { continue }
            matches.append((match, match.root.split(separator: "/").count))
        }
        return matches.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// The saved folders (listed form) at or below `tree`, in either spelling.
    public func folders(inside tree: String) -> [String] {
        let treeBytes = Array(Root.trimmed(tree).utf8)
        return roots.filter {
            Self.isComponentPrefix(treeBytes, of: Array($0.listed.utf8))
                || Self.isComponentPrefix(treeBytes, of: Array($0.resolved.utf8))
        }.map(\.listed)
    }

    /// True when a component of `path` below `root` starts with "." (the folder listing skips
    /// such files and everything inside such folders).
    public static func isHidden(path: String, under root: String) -> Bool {
        let rootBytes = Array(Root.trimmed(root).utf8)
        let pathBytes = Array(Root.trimmed(path).utf8)
        guard isComponentPrefix(rootBytes, of: pathBytes) else { return false }
        let below = pathBytes.dropFirst(rootBytes.count)
        return below.split(separator: UInt8(ascii: "/")).contains { $0.first == UInt8(ascii: ".") }
    }

    /// `prefix` equals `path` or is followed in it by "/" (whole components only).
    static func isComponentPrefix(_ prefix: [UInt8], of path: [UInt8]) -> Bool {
        guard path.starts(with: prefix) else { return false }
        if path.count == prefix.count { return true }
        if prefix == [UInt8(ascii: "/")] { return true }
        return path[prefix.count] == UInt8(ascii: "/")
    }
}
