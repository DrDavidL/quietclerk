import Foundation

/// Pure rules behind the right-click menu on search results.
public enum FileMenu {
    /// An app that can open a file, for the Open With submenu.
    public struct App: Equatable, Sendable {
        public let url: URL
        public let bundleID: String?
        public let name: String

        public init(url: URL, bundleID: String?, name: String) {
            self.url = url
            self.bundleID = bundleID
            self.name = name
        }
    }

    /// The apps in menu order: the default app first, then by name; of several copies of one app
    /// only the first given is kept (macOS lists its preferred copy first).
    public static func openWithOrder(_ apps: [App], defaultApp: URL?) -> [App] {
        let preferred = apps.first { $0.url == defaultApp }
        var seen = Set<String>()
        let distinct = ([preferred].compactMap { $0 } + apps).filter {
            seen.insert($0.bundleID ?? $0.url.path).inserted
        }
        guard let preferred else { return distinct.sorted(by: byName) }
        return [preferred] + distinct.dropFirst().sorted(by: byName)
    }

    private static func byName(_ a: App, _ b: App) -> Bool {
        a.name.localizedStandardCompare(b.name) == .orderedAscending
    }

    /// What to select once `path` leaves the list: the next row, or the previous one at the end.
    /// Paths are compared byte for byte, so two Unicode spellings of a name stay two files.
    public static func neighbor(of path: String, in paths: [String]) -> String? {
        guard let index = paths.firstIndex(where: { $0.utf8.elementsEqual(path.utf8) }) else { return nil }
        if index + 1 < paths.count { return paths[index + 1] }
        return index > 0 ? paths[index - 1] : nil
    }
}
