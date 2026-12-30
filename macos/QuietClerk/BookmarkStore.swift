import AppKit
import Combine
import FinderCoreFFI
import Foundation
import os.log

/// A folder's identity for comparing paths: the bytes of its standardized, symlink-resolved path, so
/// two folders whose names differ only by Unicode normalization stay distinct.
func folderPathKey(_ url: URL) -> [UInt8] {
    Array(url.standardizedFileURL.resolvingSymlinksInPath().path.utf8)
}

final class BookmarkStore: ObservableObject {
    /// A saved folder that resolves. Its id is the hash of its bookmark data (see
    /// `StoredBookmarks`), stable across launches and independent of its position in the list.
    struct Bookmark: Identifiable, Hashable {
        let id: String
        let url: URL
        var isEnabled: Bool
    }

    /// A saved folder that no longer resolves: it moved, was deleted, is on a disconnected drive, or
    /// macOS no longer accepts the saved permission. It is never searched or indexed, but it is
    /// listed so it can be reconnected or removed.
    struct UnavailableBookmark: Identifiable, Hashable {
        let id: String
        /// The folder's last known path, when the bookmark still gives it.
        let path: String?
        let reason: StoredBookmarks.UnavailableReason

        var displayPath: String { path ?? "Unknown folder" }
        var name: String { (displayPath as NSString).lastPathComponent }
    }

    enum StoreError: LocalizedError {
        case unreadable
        /// Saved, but the new bookmark couldn't be opened; it is listed as unavailable.
        case savedButUnavailable
        /// The unavailable folder is no longer in the list.
        case notListed
        /// The folder chosen to reconnect can't be opened; nothing was changed.
        case cannotOpen

        var errorDescription: String? {
            switch self {
            case .unreadable:
                return "The folder list couldn't be read, so it can't be changed."
            case .savedButUnavailable:
                return "The folder was saved but QuietClerk can't open it right now, so it isn't being indexed. It is listed as unavailable; remove it and add it again."
            case .notListed:
                return "That folder is no longer in the list of unavailable folders."
            case .cannotOpen:
                return "QuietClerk can't open the folder you chose, so nothing was changed."
            }
        }
    }

    @Published private(set) var bookmarks: [Bookmark] = []
    @Published private(set) var unavailable: [UnavailableBookmark] = []
    /// True when the saved list exists but cannot be read; nothing is written over it.
    @Published private(set) var isReadOnly = false
    /// Sends the resolved URL of a folder that `add(url:)` newly saved, right after the list
    /// reloads. Nothing is sent for a folder that was already saved, or for any other list change.
    let locationsAdded = PassthroughSubject<URL, Never>()

    var enabledURLs: [URL] {
        bookmarks.filter { $0.isEnabled }.map { $0.url }
    }
    var allBookmarkURLs: [URL] {
        bookmarks.map { $0.url }
    }
    private let key = "bookmarks.v1"
    private let disabledKey = "bookmarks.disabled"
    private let defaults = UserDefaults.standard

    struct ScopedURL {
        let url: URL
        let stopAccess: () -> Void
    }

    /// Access to `path` through the enabled folder it is in. Folder names are compared byte for byte,
    /// as the index does: names that differ only in Unicode form are equal as text but can be two
    /// folders, and the wrong one would give a different file.
    func scopedURL(forAbsolutePath path: String) -> ScopedURL? {
        let target = URL(fileURLWithPath: path).standardizedFileURL
        let activeBookmarks = bookmarks.filter { $0.isEnabled }

        for bookmark in activeBookmarks {
            let root = bookmark.url
            let rootStandardized = root.standardizedFileURL
            let rootComponents = rootStandardized.pathComponents
            let targetComponents = target.pathComponents

            guard targetComponents.count >= rootComponents.count else { continue }

            var isDescendant = true
            for (index, component) in rootComponents.enumerated() {
                if !component.utf8.elementsEqual(targetComponents[index].utf8) {
                    isDescendant = false
                    break
                }
            }

            guard isDescendant else { continue }
            guard root.startAccessingSecurityScopedResource() else { continue }

            var scopedURL = root
            let lastIndex = targetComponents.count - 1
            for index in rootComponents.count..<targetComponents.count {
                let component = targetComponents[index]
                let isDirectoryComponent = index < lastIndex
                scopedURL.appendPathComponent(component, isDirectory: isDirectoryComponent)
            }

            let finalURL = scopedURL
            let hasFileScope = finalURL.startAccessingSecurityScopedResource()

            return ScopedURL(
                url: finalURL,
                stopAccess: { [root] in
                    if hasFileScope {
                        finalURL.stopAccessingSecurityScopedResource()
                    }
                    root.stopAccessingSecurityScopedResource()
                }
            )
        }

        return nil
    }

    init() {
        NSLog("[BookmarkStore] Initializing BookmarkStore")
        load()
        NSLog("[BookmarkStore] Loaded %d bookmarks", bookmarks.count)
    }

    func add(url: URL) throws {
        NSLog("[BookmarkStore] Adding bookmark for: %@", url.path)
        let elements: [Any]
        switch StoredBookmarks.contents(of: defaults.object(forKey: key)) {
        case .unreadable: throw StoreError.unreadable
        case .missing: elements = []
        case .elements(let existing): elements = existing
        }
        let data = try url.bookmarkData(options: .withSecurityScope,
                                        includingResourceValuesForKeys: nil,
                                        relativeTo: nil)
        let savedBefore = Set(bookmarks.map { folderPathKey($0.url) })
        // This add's own entry, by id. Identical bookmark data already saved adds nothing.
        let newID = StoredBookmarks.id(for: data)
        let wasSaved = StoredBookmarks.entries(in: elements).contains { $0.id == newID }
        defaults.set(StoredBookmarks.appending(data, to: elements), forKey: key)
        load()
        NSLog("[BookmarkStore] Now have %d bookmarks", bookmarks.count)
        guard !wasSaved else { return }
        if unavailable.contains(where: { $0.id == newID }) {
            throw StoreError.savedButUnavailable
        }
        // A folder already saved under the same path, or another spelling of it, is not new.
        guard let added = bookmarks.first(where: { $0.id == newID }),
              !savedBefore.contains(folderPathKey(url)),
              !savedBefore.contains(folderPathKey(added.url)) else { return }
        locationsAdded.send(added.url)
    }

    /// Gives an unavailable folder a fresh permission through `url`, the folder the user just chose.
    /// Nothing saved changes unless the new permission is shown to work first.
    func reconnect(id: String, to url: URL) throws {
        // The choices below rest on which saved folders work now, not when the list was last read.
        load()
        guard case .elements(let elements) = StoredBookmarks.contents(of: defaults.object(forKey: key)) else {
            throw StoreError.unreadable
        }
        guard unavailable.contains(where: { $0.id == id }),
              StoredBookmarks.entries(in: elements).contains(where: { $0.id == id }) else {
            throw StoreError.notListed
        }
        let data: Data
        let resolved: URL
        do {
            data = try url.bookmarkData(options: .withSecurityScope,
                                        includingResourceValuesForKeys: nil,
                                        relativeTo: nil)
            var isStale = false
            resolved = try URL(resolvingBookmarkData: data, options: [.withSecurityScope],
                               relativeTo: nil, bookmarkDataIsStale: &isStale)
        } catch {
            NSLog("[BookmarkStore] Reconnect failed: %@", StoredBookmarks.logSummary(error))
            throw StoreError.cannotOpen
        }
        guard Self.canOpen(resolved) else {
            NSLog("[BookmarkStore] Reconnect failed: the new permission doesn't open the folder")
            throw StoreError.cannotOpen
        }
        let chosen = folderPathKey(resolved)
        let saved = bookmarks.filter { folderPathKey($0.url) == chosen }
        // Checked once each, so no entry can count as working here and as broken below.
        let working = Set(saved.filter { Self.canOpen($0.url) }.map(\.id))
        let alreadySaved = !working.isEmpty
        let alsoUnavailable = unavailable.filter { other in
            other.id != id
                && other.path.map { folderPathKey(URL(fileURLWithPath: $0, isDirectory: true)) } == chosen
        }
        let unusable = saved.map(\.id).filter { !working.contains($0) } + alsoUnavailable.map(\.id)
        var kept = elements
        var disabled = StoredBookmarks.disabledIDs(from: defaults.object(forKey: disabledKey))
        if !alreadySaved, let destination = unusable.first {
            // The chosen folder has entries of its own that can't be opened: the working permission
            // takes their place and keeps their switch.
            if disabled.contains(destination) { disabled.insert(id) } else { disabled.remove(id) }
        }
        for other in unusable where other != id {
            kept = StoredBookmarks.removing(id: other, from: kept)
            disabled.remove(other)
        }
        let updated = StoredBookmarks.reconnecting(
            id: id, with: data, alreadySaved: alreadySaved, elements: kept, disabled: disabled)
        defaults.set(updated.elements, forKey: key)
        defaults.set(updated.disabled.sorted(), forKey: disabledKey)
        load()
        guard !alreadySaved else { return }
        guard let added = bookmarks.first(where: { $0.id == StoredBookmarks.id(for: data) }) else {
            throw StoreError.savedButUnavailable
        }
        // Indexed now even when switched off: that only leaves a folder out of searches.
        locationsAdded.send(added.url)
    }

    private static func canOpen(_ folder: URL) -> Bool {
        guard folder.startAccessingSecurityScopedResource() else { return false }
        defer { folder.stopAccessingSecurityScopedResource() }
        return FileManager.default.isReadableFile(atPath: folder.path)
    }

    /// Removes the saved folder with this id (every copy of it). Returns false, changing nothing,
    /// when the list cannot be read or no longer holds that folder.
    @discardableResult
    func remove(id: String) -> Bool {
        guard case .elements(let elements) = StoredBookmarks.contents(of: defaults.object(forKey: key)),
              StoredBookmarks.entries(in: elements).contains(where: { $0.id == id }) else {
            return false
        }
        defaults.set(StoredBookmarks.removing(id: id, from: elements), forKey: key)
        var disabled = StoredBookmarks.disabledIDs(from: defaults.object(forKey: disabledKey))
        disabled.remove(id)
        defaults.set(Array(disabled).sorted(), forKey: disabledKey)
        load()
        return true
    }

    func setEnabled(_ enabled: Bool, id: String) {
        guard !isReadOnly else { return }
        var disabled = StoredBookmarks.disabledIDs(from: defaults.object(forKey: disabledKey))
        if enabled { disabled.remove(id) } else { disabled.insert(id) }
        saveDisabled(disabled)
    }

    func setAllEnabled(_ enabled: Bool) {
        guard !isReadOnly else { return }
        // Unavailable folders count too, so a disconnected drive stays off when it comes back.
        saveDisabled(enabled ? [] : Set(bookmarks.map(\.id) + unavailable.map(\.id)))
    }

    /// Saves the switched-off ids, keeping only folders that are still saved.
    private func saveDisabled(_ disabled: Set<String>) {
        let saved = Set(bookmarks.map(\.id) + unavailable.map(\.id))
        defaults.set(Array(disabled.intersection(saved)).sorted(), forKey: disabledKey)
        load()
    }

    /// Resolves the saved folders again, as when a watched folder was moved or deleted.
    func refresh() {
        load()
    }

    private func load() {
        let elements: [Any]
        switch StoredBookmarks.contents(of: defaults.object(forKey: key)) {
        case .unreadable:
            NSLog("[BookmarkStore] The saved folder list can't be read; leaving it untouched")
            isReadOnly = true
            bookmarks = []
            unavailable = []
            return
        case .missing: elements = []
        case .elements(let existing): elements = existing
        }
        isReadOnly = false
        let disabled = StoredBookmarks.disabledIDs(from: defaults.object(forKey: disabledKey))
        var resolved: [Bookmark] = []
        var missing: [UnavailableBookmark] = []
        for entry in StoredBookmarks.entries(in: elements) {
            do {
                var isStale = false
                let url = try URL(resolvingBookmarkData: entry.data,
                                  options: [.withSecurityScope],
                                  relativeTo: nil,
                                  bookmarkDataIsStale: &isStale)
                resolved.append(Bookmark(id: entry.id, url: url, isEnabled: !disabled.contains(entry.id)))
            } catch {
                let reason = StoredBookmarks.UnavailableReason(error)
                let summary = StoredBookmarks.logSummary(error)
                os_log("Failed to resolve a saved folder: %{public}@", summary)
                let path = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: entry.data)?.path
                missing.append(UnavailableBookmark(id: entry.id, path: path, reason: reason))
            }
        }
        bookmarks = resolved
        unavailable = missing
        NSLog("[BookmarkStore] Final bookmark count: %d (%d unavailable)", resolved.count, missing.count)
    }
}

func pickFolder(
    startingAt directory: URL? = nil, message: String? = nil, prompt: String = "Add", onPicked: (URL) -> Void
) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = prompt
    if let directory { panel.directoryURL = directory }
    if let message { panel.message = message }
    if panel.runModal() == .OK, let url = panel.urls.first {
        onPicked(url)
    }
}

// MARK: - Quick Filters

/// The Quick Filters buttons, in the user's order: built-in type filters and saved searches.
@MainActor
final class QuickFilterStore: ObservableObject {
    @Published private(set) var filters: [QuickFilter] = []
    /// True when the saved filters couldn't be read. Nothing is written (the stored value is
    /// left as it is) until the user chooses to start over.
    @Published private(set) var isUnreadable = false

    private let key = "quickFilters_v3"
    /// Filters saved by earlier versions; read once to migrate, then left in place.
    private let legacyKey = "fileTypeFilters_v2"
    private let defaults = UserDefaults.standard

    init() {
        if defaults.object(forKey: key) == nil {
            // First launch of this version: bring over the filters of earlier versions.
            filters = QuickFilters.migrate(v2: defaults.data(forKey: legacyKey))
            save()
        } else if let data = defaults.data(forKey: key),
                  let decoded = try? JSONDecoder().decode([QuickFilter].self, from: data),
                  Set(decoded.map(\.id)).count == decoded.count {
            filters = decoded
        } else {
            NSLog("[QuickFilters] The saved filters couldn't be read; showing the defaults without saving")
            isUnreadable = true
            filters = QuickFilters.migrate(v2: nil)
        }
    }

    /// Replaces unreadable saved filters with the defaults (the user's explicit choice).
    func startOver() {
        isUnreadable = false
        filters = QuickFilters.migrate(v2: defaults.data(forKey: legacyKey))
        save()
    }

    /// A new saved search goes first.
    func add(_ filter: QuickFilter) {
        guard !isUnreadable else { return }
        filters.insert(filter, at: 0)
        save()
    }

    func update(_ filter: QuickFilter) {
        guard !isUnreadable else { return }
        guard let index = filters.firstIndex(where: { $0.id == filter.id }) else { return }
        filters[index] = filter
        save()
    }

    func delete(id: String) {
        guard !isUnreadable else { return }
        filters.removeAll { $0.id == id }
        save()
    }

    /// Moves `id` before `targetID` (nil: to the end).
    func move(id: String, before targetID: String?) {
        guard !isUnreadable else { return }
        filters = QuickFilters.move(filters, id: id, before: targetID)
        save()
    }

    func restoreBuiltIns() {
        guard !isUnreadable else { return }
        filters = QuickFilters.restoreBuiltIns(filters)
        save()
    }

    private func save() {
        guard !isUnreadable else { return }
        if let encoded = try? JSONEncoder().encode(filters) {
            defaults.set(encoded, forKey: key)
        }
    }
}
