import Darwin
import Foundation

/// Finder's "Date Last Opened", read from the extended attribute LaunchServices writes when a file
/// is opened. Access time is no substitute: QuietClerk's own indexing reads every file and moves it.
/// The attribute is not part of the index because it changes without the file changing; it is read
/// at search time for a bounded set of candidates.
public enum LastOpened {
    static let attributeName = "com.apple.lastuseddate#PS"
    /// 1984-01-01 00:00:00 UTC; anything earlier is treated as malformed.
    static let earliestSeconds: Int64 = 441_763_200

    /// Seconds since 1970 for `path`, or nil when the attribute is absent, malformed or unreadable.
    /// No symlink anywhere in the path is followed, so a folder swapped for a link cannot lead the
    /// read outside the folder it was found in.
    public static func seconds(atPath path: String, now: Date = Date()) -> Int64? {
        guard !path.isEmpty, !path.contains("\u{0}") else { return nil }
        // One spare byte: an attribute longer than 16 bytes fails or reads 17, and is rejected.
        var buffer = [UInt8](repeating: 0, count: 17)
        let count = buffer.withUnsafeMutableBytes { raw in
            getxattr(path, attributeName, raw.baseAddress, raw.count, 0, XATTR_NOFOLLOW_ANY)
        }
        guard count == 16 else { return nil }
        return decode(Array(buffer[0..<16]), now: now)
    }

    /// The value is a little-endian `struct timespec`: 8 bytes of seconds, then 8 bytes of
    /// nanoseconds. Checked against Spotlight's kMDItemLastUsedDate on 329 real files (326 within
    /// 2 s; the rest differed because Spotlight had not caught up).
    static func decode(_ bytes: [UInt8], now: Date) -> Int64? {
        guard bytes.count == 16 else { return nil }
        func int64(at offset: Int) -> Int64 {
            var value: UInt64 = 0
            for index in (0..<8).reversed() {
                value = value << 8 | UInt64(bytes[offset + index])
            }
            return Int64(bitPattern: value)
        }
        let seconds = int64(at: 0)
        let nanoseconds = int64(at: 8)
        guard (0..<1_000_000_000).contains(nanoseconds) else { return nil }
        let latest = Int64(now.timeIntervalSince1970) + 86_400
        guard seconds >= earliestSeconds, seconds <= latest else { return nil }
        return seconds
    }

    /// Fills in `lastOpened` for hits inside one of `roots` (absolute paths whose access the
    /// caller holds) and returns the first `limit`, most recently opened first (oldest first when
    /// `ascending`). Hits outside every root are not read, and a root that is not an absolute path
    /// is ignored. Unknown dates come last; ties keep the incoming (relevance) order.
    /// `isCancelled` is checked between reads so a superseded search stops early (it returns []).
    public static func sorted(
        _ hits: [FinderCore.Hit],
        roots: [String],
        limit: Int,
        ascending: Bool = false,
        isCancelled: () -> Bool = { false },
        read: (String) -> Int64? = { seconds(atPath: $0) }
    ) -> [FinderCore.Hit] {
        let prefixes = roots.filter { $0.hasPrefix("/") }.map { root -> [UInt8] in
            var bytes = Array(root.utf8)
            while bytes.count > 1, bytes.last == UInt8(ascii: "/") { bytes.removeLast() }
            return bytes
        }
        func isInside(_ path: String) -> Bool {
            // Indexed paths are canonical; one with "." or ".." components could step out of the
            // root after matching its prefix, so it is never read.
            if path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." }) {
                return false
            }
            let bytes = Array(path.utf8)
            return prefixes.contains { prefix in
                if prefix == [UInt8(ascii: "/")] { return bytes.first == UInt8(ascii: "/") }
                return bytes.starts(with: prefix)
                    && (bytes.count == prefix.count || bytes[prefix.count] == UInt8(ascii: "/"))
            }
        }

        var dated: [(offset: Int, hit: FinderCore.Hit)] = []
        dated.reserveCapacity(hits.count)
        for (offset, hit) in hits.enumerated() {
            if isCancelled() { return [] }
            var copy = hit
            copy.lastOpened = isInside(hit.path) ? read(hit.path) : nil
            dated.append((offset, copy))
        }
        dated.sort { lhs, rhs in
            switch (lhs.hit.lastOpened, rhs.hit.lastOpened) {
            case let (l?, r?) where l != r: return ascending ? l < r : l > r
            case (.some, .none): return true
            case (.none, .some): return false
            default: return lhs.offset < rhs.offset
            }
        }
        return dated.prefix(max(limit, 0)).map(\.hit)
    }
}
