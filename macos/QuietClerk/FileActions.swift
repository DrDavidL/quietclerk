import AppKit
import Combine
import DocumentText

/// What happened when the user asked to open, reveal or preview an indexed file.
enum FileActionResult: Equatable {
    case done
    /// No enabled folder grants access to this file.
    case noAccess
    /// The file is only in the cloud; opening or previewing it would download it.
    case dataless
    /// The file's state could not be checked (missing or unreadable).
    case unknown
    case failed(String)

    var message: String? {
        switch self {
        case .done: return nil
        case .noAccess: return "QuietClerk doesn't have access to this file. Add or turn on its folder first."
        case .dataless: return "This file is only in the cloud. Open it from the main window to download it."
        case .unknown: return "QuietClerk can't check this file. It may have moved."
        case .failed(let reason): return reason
        }
    }
}

/// Acquires the file's folder scope and checks residency while holding it (in the App Sandbox a
/// check without the scope cannot see the file). On success `body` runs with the scope held and
/// must call `release` when it is done with the file.
private func withResidentFile(
    path: String,
    bookmarkStore: BookmarkStore,
    allowDataless: Bool = false,
    _ body: (URL, @escaping () -> Void) -> FileActionResult
) -> FileActionResult {
    guard let scoped = bookmarkStore.scopedURL(forAbsolutePath: path) else { return .noAccess }
    switch FileReader.residency(of: scoped.url) {
    case .resident:
        break
    case .dataless where allowDataless:
        break
    case .dataless:
        scoped.stopAccess()
        return .dataless
    case .unknown:
        scoped.stopAccess()
        return .unknown
    }
    return body(scoped.url, scoped.stopAccess)
}

/// Whether an indexed file's data is local, checked under its folder's scope with `stat` (never a
/// File Provider call). `unknown` when no enabled folder grants access or the file is missing.
func residency(ofIndexedFile path: String, bookmarkStore: BookmarkStore) -> FileReader.Residency {
    guard let scoped = bookmarkStore.scopedURL(forAbsolutePath: path) else { return .unknown }
    defer { scoped.stopAccess() }
    return FileReader.residency(of: scoped.url)
}

/// Which displayed results are cloud-only, checked when a row is drawn rather than tracked by
/// the indexer, and remembered briefly so scrolling or redrawing results repeats no checks.
/// The answers are forgotten when a new search starts.
@MainActor
final class CloudResidency: ObservableObject {
    private var cache = ResidencyCache(lifetime: 30)

    /// For the cloud badge: may be up to the cache's lifetime old.
    func isCloudOnly(path: String, bookmarkStore: BookmarkStore) -> Bool {
        cache.residency(of: path) { residency(ofIndexedFile: $0, bookmarkStore: bookmarkStore) } == .dataless
    }

    /// Before opening or previewing: checks now, and redraws the results so the badge agrees.
    func isCloudOnlyNow(path: String, bookmarkStore: BookmarkStore) -> Bool {
        let fresh = residency(ofIndexedFile: path, bookmarkStore: bookmarkStore)
        objectWillChange.send()
        cache.store(fresh, for: path)
        return fresh == .dataless
    }

    func forgetAll() {
        cache.removeAll()
    }
}

/// The file itself, whatever its name; a download fills it in place. A symbolic link stands for the
/// file it points to, as in `FileReader.residency`.
struct FileIdentity: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t

    nonisolated init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
    }
}

/// An indexed file's identity, read under its folder's scope; nil without access or a file.
func identity(ofIndexedFile path: String, bookmarkStore: BookmarkStore) -> FileIdentity? {
    guard let scoped = bookmarkStore.scopedURL(forAbsolutePath: path) else { return nil }
    defer { scoped.stopAccess() }
    return FileIdentity(scoped.url)
}

/// Downloads of cloud-only files that the user asked for, one file at a time and never for
/// indexing. macOS and the cloud service do the downloading; QuietClerk only asks and waits.
@MainActor
final class CloudDownloads: ObservableObject {
    /// Paths being downloaded, for the progress mark on their rows.
    @Published private(set) var inProgress: Set<String> = []

    /// How long to wait before giving up; the cloud service may still finish later.
    private static let limit: Duration = .seconds(600)
    /// An error reported sooner may be left over from an earlier attempt.
    private static let staleErrorPeriod: Duration = .seconds(3)

    private enum Check: Sendable {
        case waiting, ready, missing
        case failed(String)
    }

    nonisolated private static let changed = FileActionResult.failed(
        "The file at this location changed. Check it, then open it again.")

    /// Downloads the file the user agreed to: `agreed` is its identity from before they were asked,
    /// and nothing else that takes its name is downloaded or reported as done. `completion` runs once with `.done` when the file's data is on this Mac, or with the reason
    /// it isn't. A file already being downloaded is left to its first request.
    func download(
        path: String, agreed: FileIdentity, bookmarkStore: BookmarkStore,
        completion: @escaping @MainActor (FileActionResult) -> Void
    ) {
        guard !inProgress.contains(path) else { return }
        guard let scoped = bookmarkStore.scopedURL(forAbsolutePath: path) else {
            completion(.noAccess)
            return
        }
        inProgress.insert(path)
        Task {
            let result = await Self.wait(for: scoped.url, agreed: agreed)
            scoped.stopAccess()
            inProgress.remove(path)
            completion(result)
        }
    }

    private static func wait(for url: URL, agreed: FileIdentity) async -> FileActionResult {
        // The requests go to the cloud service's extension and can take a while, so off the main actor.
        let refusal = await Task.detached { () -> FileActionResult? in
            guard FileIdentity(url) == agreed else { return changed }
            do {
                try FileManager.default.startDownloadingUbiquitousItem(at: url)
                return nil
            } catch {
                return .failed("Couldn't start the download: \(error.localizedDescription)")
            }
        }.value
        if let refusal { return refusal }

        let started = ContinuousClock.now
        let deadline = started + limit
        var missingChecks = 0
        while ContinuousClock.now < deadline {
            switch await Task.detached(operation: { check(url) }).value {
            case .ready:
                return await Task.detached(operation: { FileIdentity(url) }).value == agreed ? .done : changed
            case .failed(let reason):
                if ContinuousClock.now - started > staleErrorPeriod { return .failed("The download failed: \(reason)") }
            case .missing:
                // The service may swap the file in as it finishes, so one miss proves nothing.
                missingChecks += 1
                if missingChecks > 5 { return .unknown }
            case .waiting: missingChecks = 0
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return .failed("The download is taking a long time. Your cloud service may still finish it; try again later.")
    }

    nonisolated private static func check(_ url: URL) -> Check {
        switch FileReader.residency(of: url) {
        case .resident: return .ready
        case .unknown: return .missing
        case .dataless:
            var fresh = url
            fresh.removeAllCachedResourceValues()
            let values = try? fresh.resourceValues(
                forKeys: [.ubiquitousItemDownloadingErrorKey, .ubiquitousItemIsDownloadingKey])
            guard values?.ubiquitousItemIsDownloading != true,
                  let error = values?.ubiquitousItemDownloadingError else { return .waiting }
            return .failed(error.localizedDescription)
        }
    }
}

/// Opens an indexed file in its default app. `completion` runs on the main actor once the
/// system reports whether the file opened.
@MainActor
func openIndexedFile(
    path: String, bookmarkStore: BookmarkStore, completion: @escaping @MainActor (FileActionResult) -> Void
) {
    let immediate = withResidentFile(path: path, bookmarkStore: bookmarkStore) { url, release in
        NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            release()
            Task { @MainActor in
                completion(error.map { .failed("Couldn't open the file: \($0.localizedDescription)") } ?? .done)
            }
        }
        return .done
    }
    if immediate != .done {
        completion(immediate)
    }
}

/// Selects an indexed file in Finder. Finder gives no completion signal, so `.done` means the
/// request was handed to Finder with access held. Cloud-only files are allowed: Finder is where a
/// user downloads them.
@MainActor
@discardableResult
func revealInFinder(path: String, bookmarkStore: BookmarkStore) -> FileActionResult {
    withResidentFile(path: path, bookmarkStore: bookmarkStore, allowDataless: true) { url, release in
        NSWorkspace.shared.activateFileViewerSelecting([url])
        release()
        return .done
    }
}

/// Shows `result` as an alert (used by the main window; the search panel shows messages inline).
@MainActor
func presentFileActionAlert(_ result: FileActionResult) {
    guard let message = result.message else { return }
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Can't Open File"
    alert.informativeText = message
    alert.addButton(withTitle: "OK")
    alert.runModal()
}
