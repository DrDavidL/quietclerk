import AppKit
import Combine
import DocumentText
import FinderCoreFFI
import UniformTypeIdentifiers
import os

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

/// Opens an indexed file in `application`, or in its default app. `completion` runs on the main actor once the
/// system reports whether the file opened.
@MainActor
func openIndexedFile(
    path: String, with application: URL? = nil, bookmarkStore: BookmarkStore,
    completion: @escaping @MainActor (FileActionResult) -> Void
) {
    let immediate = withResidentFile(path: path, bookmarkStore: bookmarkStore) { url, release in
        let finish: @Sendable (NSRunningApplication?, Error?) -> Void = { _, error in
            let result = error.map { FileActionResult.failed("Couldn't open the file: \($0.localizedDescription)") } ?? .done
            Task { @MainActor in
                release()
                completion(result)
            }
        }
        let configuration = NSWorkspace.OpenConfiguration()
        if let application {
            NSWorkspace.shared.open(
                [url], withApplicationAt: application, configuration: configuration, completionHandler: finish)
        } else {
            NSWorkspace.shared.open(url, configuration: configuration, completionHandler: finish)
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

/// The apps that open this kind of file, chosen by its extension so a cloud-only file isn't touched.
@MainActor
func appsToOpen(path: String) -> (apps: [FileMenu.App], defaultApp: URL?) {
    let type = UTType(filenameExtension: (path as NSString).pathExtension) ?? .data
    let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: type)
    let apps = NSWorkspace.shared.urlsForApplications(toOpen: type).map { url in
        FileMenu.App(
            url: url, bundleID: Bundle(url: url)?.bundleIdentifier,
            name: FileManager.default.displayName(atPath: url.path))
    }
    return (FileMenu.openWithOrder(apps, defaultApp: defaultApp), defaultApp)
}

/// Puts the file on the pasteboard, as Finder's Copy does. The access that comes with it is granted
/// while the folder's scope is held. A cloud-only file is not downloaded.
@MainActor
func copyIndexedFile(
    path: String, bookmarkStore: BookmarkStore, to pasteboard: NSPasteboard = .general
) -> FileActionResult {
    withResidentFile(path: path, bookmarkStore: bookmarkStore, allowDataless: true) { url, release in
        defer { release() }
        pasteboard.clearContents()
        return pasteboard.writeObjects([url as NSURL]) ? .done : .failed("Couldn't copy the file.")
    }
}

/// The file Free Up Space would act on, or nil when it doesn't apply: the file must be on this Mac
/// and its cloud service able to fetch it again.
/// The service is asked, for this one file, but never waited for longer than a moment: without an
/// answer the menu goes without the item.
@MainActor
func evictableFile(path: String, bookmarkStore: BookmarkStore) -> FileIdentity? {
    guard let scoped = bookmarkStore.scopedURL(forAbsolutePath: path) else { return nil }
    guard FileReader.residency(of: scoped.url) == .resident, let identity = FileIdentity(scoped.url) else {
        scoped.stopAccess()
        return nil
    }
    let url = scoped.url
    let answer = OSAllocatedUnfairLock(initialState: false)
    let answered = DispatchSemaphore(value: 0)
    let stopAccess = scoped.stopAccess
    DispatchQueue.global(qos: .userInitiated).async {
        let isCloudFile = FileManager.default.isUbiquitousItem(at: url)
        answer.withLock { $0 = isCloudFile }
        answered.signal()
        DispatchQueue.main.async { stopAccess() }
    }
    let isCloudFile = answered.wait(timeout: .now() + .milliseconds(150)) == .success && answer.withLock { $0 }
    return isCloudFile ? identity : nil
}

/// Removes the local copy of a cloud file; the cloud keeps it. macOS refuses when the file isn't
/// fully uploaded. Only `agreed`, the file the menu was opened for, is touched.
@MainActor
func freeUpSpace(
    path: String, agreed: FileIdentity, bookmarkStore: BookmarkStore, completion: @escaping @MainActor (FileActionResult) -> Void
) {
    guard let scoped = bookmarkStore.scopedURL(forAbsolutePath: path) else {
        completion(.noAccess)
        return
    }
    let url = scoped.url
    Task {
        let result = await Task.detached { () -> FileActionResult in
            guard FileIdentity(url) == agreed else {
                return .failed("The file at this location changed, so nothing was done.")
            }
            do {
                try FileManager.default.evictUbiquitousItem(at: url)
                return .done
            } catch {
                return .failed("Couldn't free up space: \(error.localizedDescription)")
            }
        }.value
        scoped.stopAccess()
        completion(result)
    }
}

/// A directory entry that may go to the Trash: a regular file, or a symbolic link itself (never what
/// it points to). A folder is refused, even one that has taken an indexed file's name.
struct TrashableEntry: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t

    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFLNK else { return nil }
        device = info.st_dev
        inode = info.st_ino
    }
}

/// The entry at `path` as it is now, to be confirmed by the user; nil when it can't go to the Trash.
@MainActor
func trashableEntry(atIndexedPath path: String, bookmarkStore: BookmarkStore) -> TrashableEntry? {
    guard let scoped = bookmarkStore.scopedURL(forAbsolutePath: path) else { return nil }
    defer { scoped.stopAccess() }
    return TrashableEntry(scoped.url)
}

/// Moves the entry the user confirmed to the Trash; anything else now at `path` is left alone.
@MainActor
func moveToTrash(
    path: String, agreed: TrashableEntry, bookmarkStore: BookmarkStore,
    completion: @escaping @MainActor (FileActionResult) -> Void
) {
    guard let scoped = bookmarkStore.scopedURL(forAbsolutePath: path) else {
        completion(.noAccess)
        return
    }
    guard TrashableEntry(scoped.url) == agreed else {
        scoped.stopAccess()
        completion(.failed("The file at this location changed, so nothing was moved."))
        return
    }
    let stopAccess = scoped.stopAccess
    NSWorkspace.shared.recycle([scoped.url]) { _, error in
        let result = error.map { FileActionResult.failed("Couldn't move the file to the Trash: \($0.localizedDescription)") } ?? .done
        Task { @MainActor in
            stopAccess()
            completion(result)
        }
    }
}

/// One use of the share menu. It keeps its own access to the file until the chosen service is done,
/// so a later share can't cut off an earlier one.
@MainActor
final class ShareSession: NSObject, @preconcurrency NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private static var active: Set<ShareSession> = []
    /// For services that never report back.
    private static let limit: Duration = .seconds(3600)

    private let picker: NSSharingServicePicker
    private let stopAccess: () -> Void

    private init(url: URL, stopAccess: @escaping () -> Void) {
        picker = NSSharingServicePicker(items: [url])
        self.stopAccess = stopAccess
    }

    /// Shows the share menu for a file on this Mac at `point` in `view`.
    static func start(path: String, bookmarkStore: BookmarkStore, at point: NSPoint, in view: NSView) -> FileActionResult {
        withResidentFile(path: path, bookmarkStore: bookmarkStore) { url, release in
            let session = ShareSession(url: url, stopAccess: release)
            active.insert(session)
            session.picker.delegate = session
            let x = min(max(point.x, view.bounds.minX), view.bounds.maxX - 1)
            let y = min(max(point.y, view.bounds.minY), view.bounds.maxY - 1)
            session.picker.show(relativeTo: NSRect(x: x, y: y, width: 1, height: 1), of: view, preferredEdge: .minY)
            Task { [weak session] in
                try? await Task.sleep(for: limit)
                session?.end()
            }
            return .done
        }
    }

    private func end() {
        guard Self.active.remove(self) != nil else { return }
        stopAccess()
    }

    func sharingServicePicker(
        _ picker: NSSharingServicePicker, delegateFor service: NSSharingService
    ) -> (any NSSharingServiceDelegate)? { self }

    func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        if service == nil { end() }
    }

    nonisolated func sharingService(_ service: NSSharingService, didShareItems items: [Any]) {
        Task { @MainActor in self.end() }
    }

    nonisolated func sharingService(_ service: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        let cancelled = (error as? CocoaError)?.code == .userCancelled
        let message = error.localizedDescription
        Task { @MainActor in
            self.end()
            if !cancelled { presentFileActionAlert(.failed(message), title: "Can't Share File") }
        }
    }
}

/// Shows `result` as an alert (used by the main window; the search panel shows messages inline).
@MainActor
func presentFileActionAlert(_ result: FileActionResult, title: String = "Can't Open File") {
    guard let message = result.message else { return }
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: "OK")
    alert.runModal()
}
