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

    /// A saved folder that no longer resolves (moved, deleted, or on a disconnected drive). It is
    /// never searched or indexed, but it is listed so it can be removed.
    struct UnavailableBookmark: Identifiable, Hashable {
        let id: String
        let displayPath: String
    }

    enum StoreError: LocalizedError {
        case unreadable
        /// Saved, but the new bookmark couldn't be opened; it is listed as unavailable.
        case savedButUnavailable

        var errorDescription: String? {
            switch self {
            case .unreadable:
                return "The folder list couldn't be read, so it can't be changed."
            case .savedButUnavailable:
                return "The folder was saved but QuietClerk can't open it right now, so it isn't being indexed. It is listed as unavailable; remove it and add it again."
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
                if component != targetComponents[index] {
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
            var isStale = false
            if let url = try? URL(resolvingBookmarkData: entry.data,
                                  options: [.withSecurityScope],
                                  relativeTo: nil,
                                  bookmarkDataIsStale: &isStale) {
                resolved.append(Bookmark(id: entry.id, url: url, isEnabled: !disabled.contains(entry.id)))
            } else {
                NSLog("[BookmarkStore] Failed to resolve a bookmark")
                os_log("Failed to resolve bookmark")
                let path = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: entry.data)?.path
                missing.append(UnavailableBookmark(id: entry.id, displayPath: path ?? "Unknown folder"))
            }
        }
        bookmarks = resolved
        unavailable = missing
        NSLog("[BookmarkStore] Final bookmark count: %d (%d unavailable)", resolved.count, missing.count)
    }
}

func pickFolder(
    startingAt directory: URL? = nil, message: String? = nil, onPicked: (URL) -> Void
) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "Add"
    if let directory { panel.directoryURL = directory }
    if let message { panel.message = message }
    if panel.runModal() == .OK, let url = panel.urls.first {
        onPicked(url)
    }
}

// MARK: - File Type Filters

struct FileTypeFilter: Codable, Identifiable {
    let id: String
    var name: String
    var extensions: [String]
    var icon: String

    var queryString: String {
        extensions.map { "ext:\($0)" }.joined(separator: " OR ")
    }
}

@MainActor
final class FileTypeFilters: ObservableObject {
    @Published var filters: [FileTypeFilter] = []

    private let userDefaultsKey = "fileTypeFilters_v2"  // Changed to v2 to force reload of new filters

    init() {
        loadFilters()
    }

    private func loadFilters() {
        if let data = UserDefaults.standard.data(forKey: userDefaultsKey),
           let decoded = try? JSONDecoder().decode([FileTypeFilter].self, from: data) {
            filters = decoded
        } else {
            // Default filters
            filters = [
                FileTypeFilter(
                    id: "alloffice",
                    name: "All Office",
                    extensions: ["doc", "docx", "ppt", "pptx", "xls", "xlsx", "pdf"],
                    icon: "doc.text"
                ),
                FileTypeFilter(
                    id: "doc",
                    name: "DOC",
                    extensions: ["doc", "docx"],
                    icon: "doc.richtext"
                ),
                FileTypeFilter(
                    id: "pdf",
                    name: "PDF",
                    extensions: ["pdf"],
                    icon: "doc.fill"
                ),
                FileTypeFilter(
                    id: "xls",
                    name: "XLS",
                    extensions: ["xls", "xlsx"],
                    icon: "tablecells"
                ),
                FileTypeFilter(
                    id: "ppt",
                    name: "PPT",
                    extensions: ["ppt", "pptx"],
                    icon: "rectangle.on.rectangle"
                ),
                FileTypeFilter(
                    id: "code",
                    name: "Code",
                    extensions: ["swift", "py", "js", "ts", "tsx", "jsx", "c", "cpp", "h", "m", "java", "go", "rs", "rb", "php"],
                    icon: "chevron.left.forwardslash.chevron.right"
                ),
                FileTypeFilter(
                    id: "images",
                    name: "Images",
                    extensions: ["jpg", "jpeg", "png", "gif", "bmp", "tiff", "svg", "webp", "heic"],
                    icon: "photo"
                ),
                FileTypeFilter(
                    id: "videos",
                    name: "Videos",
                    extensions: ["mp4", "mov", "avi", "mkv", "webm", "m4v", "flv"],
                    icon: "film"
                ),
                FileTypeFilter(
                    id: "custom",
                    name: "Custom",
                    extensions: ["txt", "md", "rtf", "csv", "json", "xml", "yml", "yaml"],
                    icon: "slider.horizontal.3"
                )
            ]
            saveFilters()
        }
    }

    func saveFilters() {
        if let encoded = try? JSONEncoder().encode(filters) {
            UserDefaults.standard.set(encoded, forKey: userDefaultsKey)
        }
    }

    func updateFilter(id: String, extensions: [String]) {
        if let index = filters.firstIndex(where: { $0.id == id }) {
            filters[index].extensions = extensions
            saveFilters()
        }
    }

    func resetToDefaults() {
        UserDefaults.standard.removeObject(forKey: userDefaultsKey)
        loadFilters()
    }
}
