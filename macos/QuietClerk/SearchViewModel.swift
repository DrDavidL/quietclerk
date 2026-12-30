import Foundation
import FinderCoreFFI

@MainActor
final class SearchViewModel: ObservableObject {
    @Published var query: String = ""
    @Published var scope: FinderCore.Scope = .both
    /// File types to search; empty means all. Kept apart from the words in `query`.
    @Published var extensions: Set<String> = []
    @Published private(set) var results: [FinderCore.Hit] = []
    @Published private(set) var isSearching = false
    /// True when the last search failed, as opposed to finding nothing.
    @Published private(set) var searchFailed = false

    var sort: SortOption = .savedDefault
    /// Oldest first instead of newest first (date sorts only).
    var ascending = false
    /// Enabled folders (resolved security-scoped bookmark URLs). Searches look only inside these;
    /// an empty list finds nothing.
    var activeRoots: [URL] = []

    /// True when there is something to search for: words, or file types alone.
    var hasSearch: Bool {
        !extensions.isEmpty || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var searchTask: Task<Void, Never>?
    private var searchToken = 0
    private let searchExecutor: FinderCoreSearchExecutor

    init(indexCoordinator: IndexCoordinator) {
        searchExecutor = FinderCoreSearchExecutor(indexCoordinator: indexCoordinator)
    }

    func runSearch(limit: Int? = nil, debounce: Duration? = nil) {
        searchToken += 1
        let token = searchToken
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hasSearch {
            results = []
            searchFailed = false
            isSearching = false
            return
        }

        let scope = self.scope
        let extensions = self.extensions.sorted()
        let roots = activeRoots
        let sort = self.sort
        let ascending = sort.isDateSort && self.ascending
        let resultLimit = limit ?? 200
        // Searching from the moment it is asked for (including the typing pause), so an empty list
        // never reads as "no matches" and an old failure never seems to belong to this search.
        isSearching = true
        searchFailed = false
        searchTask = Task { [weak self] in
            if let debounce {
                try? await Task.sleep(for: debounce)
            }
            guard let self, !Task.isCancelled, token == self.searchToken else { return }
            let outcome = await self.searchExecutor.search(
                term: trimmed, scope: scope, extensions: extensions, roots: roots, limit: resultLimit, sort: sort,
                ascending: ascending)
            guard !Task.isCancelled, token == self.searchToken else { return }
            self.isSearching = false
            // Results from an index that was reset while the search ran are dropped.
            guard outcome.generation == self.searchExecutor.currentGeneration else {
                self.results = []
                return
            }
            switch outcome.result {
            case .success(let hits):
                self.searchFailed = false
                self.results = Array(hits.prefix(resultLimit))
            case .failure:
                self.searchFailed = true
                self.results = []
            }
        }
    }

    /// Takes one file off the current results, as after it went to the Trash. The index drops it a
    /// moment later, when the folder watcher reports the change.
    func removeResult(path: String) {
        results.removeAll { $0.path.utf8.elementsEqual(path.utf8) }
    }

    /// Drops any running search and the current results (for example when access is lost or the
    /// folder selection changes).
    func invalidate() {
        searchToken += 1
        searchTask?.cancel()
        results = []
        isSearching = false
        searchFailed = false
    }

    func clear() {
        invalidate()
        query = ""
        extensions = []
        searchFailed = false
    }
}

/// The result order the user picked. Relevance and the stored dates are ranked by the index across
/// every match; Last opened is read from the files at search time, so it orders the
/// `SortOption.lastOpenedCandidates` best matches.
enum SortOption: String, Hashable, CaseIterable {
    case relevance
    case modified
    case created
    case added
    case lastOpened

    static let lastOpenedCandidates = 1000

    /// UserDefaults key of the default sort chosen in Settings (raw value).
    static let storageKey = "search.defaultSort"

    /// The sort new main windows and each search-panel opening start with; Relevance when
    /// nothing (or an unknown value) is saved.
    static var savedDefault: SortOption {
        UserDefaults.standard.string(forKey: storageKey).flatMap(SortOption.init(rawValue:)) ?? .relevance
    }

    var title: String {
        switch self {
        case .relevance: return "Relevance"
        case .modified: return "Modified"
        case .created: return "Created"
        case .added: return "Added"
        case .lastOpened: return "Last Opened"
        }
    }

    /// The order the index applies; Last opened starts from relevance.
    var indexSort: FinderCore.Sort {
        switch self {
        case .relevance, .lastOpened: return .relevance
        case .modified: return .modified
        case .created: return .created
        case .added: return .added
        }
    }

    var isDateSort: Bool { self != .relevance }

    /// The date this sort orders by, in seconds since 1970; nil when unknown or not a date sort.
    func date(of hit: FinderCore.Hit) -> Int64? {
        switch self {
        case .relevance: return nil
        case .modified: return hit.mtime
        case .created: return hit.created
        case .added: return hit.added
        case .lastOpened: return hit.lastOpened
        }
    }
}

actor FinderCoreSearchExecutor {
    private let indexCoordinator: IndexCoordinator

    init(indexCoordinator: IndexCoordinator) {
        self.indexCoordinator = indexCoordinator
    }

    nonisolated var currentGeneration: Int { indexCoordinator.indexGeneration }

    func search(
        term: String,
        scope: FinderCore.Scope,
        extensions: [String],
        roots: [URL],
        limit: Int,
        sort: SortOption,
        ascending: Bool
    ) -> (generation: Int, result: Result<[FinderCore.Hit], FinderCore.SearchError>) {
        // A search superseded while it waited for this actor does no work.
        if Task.isCancelled { return (currentGeneration, .success([])) }
        let paths = roots.map { $0.standardizedFileURL.path }
        // Last opened orders exactly the best `lastOpenedCandidates` matches, as the UI says.
        let candidates = sort == .lastOpened ? SortOption.lastOpenedCandidates : limit
        let outcome = indexCoordinator.search(
            term, scope: scope, roots: paths, limit: Int32(candidates), sort: sort.indexSort,
            ascending: ascending, extensions: extensions)
        guard sort == .lastOpened, case .success(let hits) = outcome.result, !Task.isCancelled else { return outcome }
        return (outcome.generation, .success(Self.orderByLastOpened(
            hits, roots: roots, limit: min(limit, candidates), ascending: ascending)))
    }

    /// Reads each candidate's last-opened date while holding access to the folders it may come
    /// from. Only folders whose access actually started are trusted; a hit outside them keeps an
    /// unknown date and is not read.
    private static func orderByLastOpened(
        _ hits: [FinderCore.Hit], roots: [URL], limit: Int, ascending: Bool
    ) -> [FinderCore.Hit] {
        var granted: [URL] = []
        for root in roots where root.startAccessingSecurityScopedResource() {
            granted.append(root)
        }
        defer { granted.forEach { $0.stopAccessingSecurityScopedResource() } }
        return LastOpened.sorted(
            hits, roots: granted.map { $0.standardizedFileURL.path }, limit: limit, ascending: ascending,
            isCancelled: { Task.isCancelled })
    }
}
