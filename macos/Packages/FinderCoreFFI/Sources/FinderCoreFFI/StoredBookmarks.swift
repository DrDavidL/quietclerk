import CryptoKit
import Foundation

/// Pure rules for the saved folder list (`bookmarks.v1`, an array of bookmark `Data`) and the
/// list of switched-off folders. A folder's id is the SHA-256 of its bookmark data, so identical
/// entries act as one folder and no position in the array is ever used as an identity. Elements
/// that are not `Data` are never shown but are kept on every write, so nothing saved is lost.
public enum StoredBookmarks {
    /// What the stored folder value holds.
    public enum Contents {
        /// Nothing saved yet.
        case missing
        /// A value that is not an array: the list cannot be read, and nothing may be written over it.
        case unreadable
        /// The stored array, every element kept as found.
        case elements([Any])
    }

    public static func contents(of value: Any?) -> Contents {
        guard let value else { return .missing }
        guard let array = value as? [Any] else { return .unreadable }
        return .elements(array)
    }

    public static func id(for data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The bookmarks in stored order, one per id (the first occurrence wins).
    public static func entries(in elements: [Any]) -> [(id: String, data: Data)] {
        var seen = Set<String>()
        var result: [(id: String, data: Data)] = []
        for element in elements {
            guard let data = element as? Data else { continue }
            let id = id(for: data)
            if seen.insert(id).inserted { result.append((id, data)) }
        }
        return result
    }

    /// `elements` with every bookmark of `id` removed; everything else, readable or not, stays.
    public static func removing(id: String, from elements: [Any]) -> [Any] {
        elements.filter { element in
            guard let data = element as? Data else { return true }
            return Self.id(for: data) != id
        }
    }

    /// `elements` with `data` appended, unless that bookmark is already saved.
    public static func appending(_ data: Data, to elements: [Any]) -> [Any] {
        let id = id(for: data)
        if entries(in: elements).contains(where: { $0.id == id }) { return elements }
        return elements + [data]
    }

    /// The saved list and switched-off ids after the broken folder `id` is reconnected through the new
    /// bookmark `data`: it takes the old one's place and stays off if that was off. Other copies of
    /// `id` go. When the folder is already saved (`alreadySaved`, or the same data), the broken entry
    /// is only removed and the saved one keeps its own setting.
    public static func reconnecting(
        id: String, with data: Data, alreadySaved: Bool, elements: [Any], disabled: Set<String>
    ) -> (elements: [Any], disabled: Set<String>) {
        let newID = Self.id(for: data)
        guard newID != id else { return (elements, disabled) }
        var disabled = disabled
        let wasDisabled = disabled.remove(id) != nil
        if alreadySaved || entries(in: elements).contains(where: { $0.id == newID }) {
            return (removing(id: id, from: elements), disabled)
        }
        if wasDisabled { disabled.insert(newID) }
        var replaced = false
        let updated: [Any] = elements.compactMap { element in
            guard let old = element as? Data, Self.id(for: old) == id else { return element }
            defer { replaced = true }
            return replaced ? nil : data
        }
        return (updated, disabled)
    }

    /// Why a saved folder can't be opened.
    public enum UnavailableReason: Equatable, Sendable {
        /// The folder isn't there: moved, deleted, or on a disconnected drive.
        case notFound
        /// Anything else. macOS then usually no longer accepts the saved permission, as after the
        /// login keychain was reset, and the folder itself may be fine.
        case permissionUnusable

        public init(_ error: Error) {
            let missing = StoredBookmarks.chain(error).contains { error in
                switch error.domain {
                case NSCocoaErrorDomain:
                    return error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError
                case NSPOSIXErrorDomain: return error.code == Int(ENOENT)
                default: return false
                }
            }
            self = missing ? .notFound : .permissionUnusable
        }
    }

    /// The error's domain and code, then its underlying errors', for the log. It never includes
    /// messages or user info, which can hold paths.
    public static func logSummary(_ error: Error) -> String {
        chain(error).map { "\($0.domain) \($0.code)" }.joined(separator: " < ")
    }

    private static func chain(_ error: Error) -> [NSError] {
        var result: [NSError] = []
        var next: NSError? = error as NSError
        while let error = next, result.count < 5 {
            result.append(error)
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return result
    }

    /// The switched-off ids, read element by element: a malformed element is skipped without
    /// losing the others. Anything that is not an array means nothing is switched off.
    public static func disabledIDs(from value: Any?) -> Set<String> {
        guard let array = value as? [Any] else { return [] }
        return Set(array.compactMap { $0 as? String })
    }
}
