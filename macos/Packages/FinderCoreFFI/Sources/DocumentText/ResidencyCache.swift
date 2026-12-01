import Foundation

/// Recent residency answers per path, kept for `lifetime` seconds, so redrawing a list of results
/// does not repeat a check for every row. Holds at most `capacity` answers; when full, expired
/// answers are dropped first, then all of them. Not synchronized: use it from one actor.
public struct ResidencyCache: Sendable {
    public let lifetime: TimeInterval
    public let capacity: Int
    private var entries: [String: (residency: FileReader.Residency, checkedAt: Date)] = [:]

    public init(lifetime: TimeInterval, capacity: Int = 2_000) {
        self.lifetime = lifetime
        self.capacity = max(capacity, 1)
    }

    public var count: Int { entries.count }

    /// The remembered answer for `path`, or `check(path)` (remembered) when there is none or it
    /// is older than `lifetime`.
    public mutating func residency(
        of path: String, now: Date = Date(), check: (String) -> FileReader.Residency
    ) -> FileReader.Residency {
        if let entry = entries[path], isFresh(entry.checkedAt, now: now) {
            return entry.residency
        }
        let residency = check(path)
        store(residency, for: path, now: now)
        return residency
    }

    /// Remembers an answer found elsewhere, such as a fresh check before opening the file.
    public mutating func store(_ residency: FileReader.Residency, for path: String, now: Date = Date()) {
        if entries[path] == nil && entries.count >= capacity {
            entries = entries.filter { isFresh($0.value.checkedAt, now: now) }
            if entries.count >= capacity { entries.removeAll() }
        }
        entries[path] = (residency, now)
    }

    public mutating func removeAll() {
        entries.removeAll()
    }

    private func isFresh(_ checkedAt: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(checkedAt)
        return age >= 0 && age < lifetime
    }
}
