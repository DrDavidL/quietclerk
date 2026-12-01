import Foundation
import FinderCoreFFI

@MainActor
final class SearchViewModel: ObservableObject {
    @Published var query: String = ""
    @Published var scope: FinderCore.Scope = .both
    @Published private(set) var results: [FinderCore.Hit] = []
    @Published private(set) var isSearching = false
    /// True when the last search failed, as opposed to finding nothing.
    @Published private(set) var searchFailed = false

    var sort: SortOption = .score
    /// Enabled folders. Searches look only inside these; an empty list finds nothing.
    var activeRootPaths: [String] = []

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
        if trimmed.isEmpty {
            results = []
            searchFailed = false
            isSearching = false
            return
        }

        let scope = self.scope
        let roots = activeRootPaths
        let sortByModified = sort == .modified
        let resultLimit = limit ?? 200
        searchTask = Task { [weak self] in
            if let debounce {
                try? await Task.sleep(for: debounce)
            }
            guard let self, !Task.isCancelled, token == self.searchToken else { return }
            self.isSearching = true
            let outcome = await self.searchExecutor.search(
                term: trimmed, scope: scope, roots: roots, limit: resultLimit,
                sortByModifiedDescending: sortByModified)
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

    /// Drops any running search and the current results (for example when access is lost or the
    /// folder selection changes).
    func invalidate() {
        searchToken += 1
        searchTask?.cancel()
        results = []
        isSearching = false
    }

    func clear() {
        invalidate()
        query = ""
        searchFailed = false
    }
}

enum SortOption: Hashable {
    case score
    case modified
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
        roots: [String],
        limit: Int,
        sortByModifiedDescending: Bool
    ) -> (generation: Int, result: Result<[FinderCore.Hit], FinderCore.SearchError>) {
        indexCoordinator.search(
            term, scope: scope, roots: roots, limit: Int32(limit),
            sortByModifiedDescending: sortByModifiedDescending)
    }
}
