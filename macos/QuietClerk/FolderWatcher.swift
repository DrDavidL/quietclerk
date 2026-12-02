import CoreServices
import FinderCoreFFI
import Foundation

/// Watches every saved folder with FSEvents and records what changed in the index coordinator's
/// change ledger, then asks for a drain once the changes settle.
///
/// Owned by `AppDelegate`, so it runs whether or not a window is open. Paths are recorded as
/// FSEvents reports them; the coordinator maps them onto the saved folders when it indexes them.
final class FolderWatcher: @unchecked Sendable {
    /// Seconds of quiet before a drain, and the longest a busy folder waits for one.
    private static let settleDelay: TimeInterval = 3
    private static let maxDelay: TimeInterval = 15

    private let coordinator: IndexCoordinator
    private let onSettled: @MainActor () -> Void
    private let onRootChanged: @MainActor () -> Void
    /// FSEvents callbacks and the debounce run here.
    private let queue = DispatchQueue(label: "app.quietclerk.folderWatcher")

    // Main actor only.
    private var stream: FSEventStreamRef?
    private var scopedFolders: [URL] = []
    /// The folders the current stream fully covers; nil until a setup succeeds for every folder.
    private var watchedKeys: [[UInt8]]?
    private var requestedFolders: [URL] = []
    private var retryItem: DispatchWorkItem?
    private var retryDelay: TimeInterval = 30
    /// A setup failed since the last complete one, so changes may have been missed.
    private var setupFailed = false

    // `queue` only.
    private var watched = WatchedPaths(roots: [])
    private var firstPendingEvent: Date?
    private var settleItem: DispatchWorkItem?

    init(
        coordinator: IndexCoordinator,
        onSettled: @escaping @MainActor () -> Void,
        onRootChanged: @escaping @MainActor () -> Void
    ) {
        self.coordinator = coordinator
        self.onSettled = onSettled
        self.onRootChanged = onRootChanged
    }

    /// Call `stop()` before releasing a watcher: the stream holds an unretained pointer to it,
    /// and only `stop()` waits for a callback already running on `queue`.
    deinit {
        // A last resort for a watcher released without `stop()`.
        if let stream { Self.stop(stream) }
        for folder in scopedFolders { folder.stopAccessingSecurityScopedResource() }
    }

    /// Watches exactly `folders`. The new stream starts before the old one stops, and the old
    /// one's pending events are flushed first, so no change falls between them. If the new stream
    /// can't start, the old one keeps running; a failed setup (stream or a folder's access) is
    /// retried with backoff, and a full listing is owed for what went unwatched.
    @MainActor
    func update(folders: [URL]) {
        requestedFolders = folders
        let keys = folders.map(folderPathKey).sorted { $0.lexicographicallyPrecedes($1) }
        guard keys != watchedKeys else { return }

        var scoped: [URL] = []
        for folder in folders {
            if folder.startAccessingSecurityScopedResource() {
                scoped.append(folder)
            } else {
                NSLog("[Watch] Can't access %@ yet; will retry", folder.path)
            }
        }
        let roots = scoped.map {
            WatchedPaths.Root(listed: $0.path, resolved: $0.resolvingSymlinksInPath().path)
        }
        // Each spelling once, compared by bytes (String equality would merge NFC and NFD forms).
        var seenPaths = Set<[UInt8]>()
        let paths = roots.flatMap { [$0.listed, $0.resolved] }.filter { seenPaths.insert(Array($0.utf8)).inserted }

        // The new map is in place before the new stream can deliver anything; the old stream's
        // events map against it too (they are re-mapped onto saved folders when drained anyway).
        let previousMap = queue.sync { () -> WatchedPaths in
            let previous = watched
            watched = WatchedPaths(roots: roots)
            return previous
        }
        var newStream: FSEventStreamRef?
        if !paths.isEmpty {
            newStream = makeStream(paths: paths)
            if newStream == nil {
                NSLog("[Watch] Couldn't start watching; keeping the previous watch and retrying")
                queue.sync { watched = previousMap }
                for folder in scoped { folder.stopAccessingSecurityScopedResource() }
                coordinator.recordChanges([], rescanAll: true)
                requestSettle()
                setupFailed = true
                scheduleRetry()
                return
            }
        }

        if let old = stream {
            FSEventStreamFlushSync(old)
            Self.stop(old)
        }
        for folder in scopedFolders { folder.stopAccessingSecurityScopedResource() }
        stream = newStream
        scopedFolders = scoped

        if setupFailed {
            // Coverage is back after a gap: anything changed meanwhile needs a listing that
            // starts from now (one done during the gap doesn't count).
            coordinator.recordChanges([], rescanAll: true)
            requestSettle()
            setupFailed = false
        }
        if scoped.count == folders.count {
            watchedKeys = keys
            retryItem?.cancel()
            retryItem = nil
            retryDelay = 30
        } else {
            setupFailed = true
            // Changes in the folders that couldn't be opened are found by a full listing.
            watchedKeys = nil
            coordinator.recordChanges([], rescanAll: true)
            requestSettle()
            scheduleRetry()
        }
    }

    /// Stops watching (also used before the app quits).
    @MainActor
    func stop() {
        retryItem?.cancel()
        retryItem = nil
        if let stream {
            Self.stop(stream)
            self.stream = nil
        }
        queue.sync {
            // Let any callback already running finish, and drop a pending drain request.
            settleItem?.cancel()
            settleItem = nil
            firstPendingEvent = nil
        }
        for folder in scopedFolders { folder.stopAccessingSecurityScopedResource() }
        scopedFolders = []
        watchedKeys = nil
    }

    @MainActor
    private func scheduleRetry() {
        guard retryItem == nil else { return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 600)
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retryItem = nil
            self.update(folders: self.requestedFolders)
        }
        retryItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func makeStream(paths: [String]) -> FSEventStreamRef? {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault, Self.callback, &context, paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags)
        else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        return stream
    }

    private static func stop(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private static let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
        guard let info else { return }
        let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
        let cfPaths = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray
        var events: [(String, FSEventStreamEventFlags)] = []
        for index in 0..<count {
            guard let path = cfPaths[index] as? String else { continue }
            events.append((path, flags[index]))
        }
        watcher.handle(events)
    }

    /// Runs on `queue`.
    private func handle(_ events: [(path: String, flags: FSEventStreamEventFlags)]) {
        var changes: [(String, ChangeLedger.Kind)] = []
        var rescanAll = false
        var rootChanged = false
        func has(_ flags: FSEventStreamEventFlags, _ flag: Int) -> Bool { flags & UInt32(flag) != 0 }

        for (path, flags) in events {
            // Lost events first: they say nothing about where the changes were.
            if has(flags, kFSEventStreamEventFlagUserDropped) || has(flags, kFSEventStreamEventFlagKernelDropped)
                || has(flags, kFSEventStreamEventFlagEventIdsWrapped) {
                rescanAll = true
                continue
            }
            if has(flags, kFSEventStreamEventFlagRootChanged) {
                rescanAll = true
                rootChanged = true
                continue
            }
            if has(flags, kFSEventStreamEventFlagHistoryDone) { continue }
            let match = watched.map(eventPath: path)
            // A volume mounted or unmounted inside a folder changes everything below that point.
            if has(flags, kFSEventStreamEventFlagMustScanSubDirs) || has(flags, kFSEventStreamEventFlagMount)
                || has(flags, kFSEventStreamEventFlagUnmount) {
                if match != nil {
                    changes.append((path, .tree))
                } else {
                    rescanAll = true
                }
                continue
            }
            // Outside every watched folder, or hidden below one (the listing skips those too).
            guard let match, !WatchedPaths.isHidden(path: match.path, under: match.root) else { continue }
            if has(flags, kFSEventStreamEventFlagItemIsDir) {
                // A folder created, moved or deleted changes everything inside it; other folder
                // events (attributes, Finder info) change no file.
                if has(flags, kFSEventStreamEventFlagItemCreated) || has(flags, kFSEventStreamEventFlagItemRenamed)
                    || has(flags, kFSEventStreamEventFlagItemRemoved) {
                    changes.append((path, .tree))
                }
            } else {
                changes.append((path, .file))
            }
        }

        guard !changes.isEmpty || rescanAll else { return }
        coordinator.recordChanges(changes, rescanAll: rescanAll)
        if rootChanged {
            let onRootChanged = onRootChanged
            DispatchQueue.main.async { onRootChanged() }
        }
        scheduleSettle()
    }

    /// Runs on `queue`: a drain 3 s after the last event, but no later than 15 s after the first.
    private func scheduleSettle() {
        let now = Date()
        let first = firstPendingEvent ?? now
        firstPendingEvent = first
        settleItem?.cancel()
        let delay = max(0, min(Self.settleDelay, Self.maxDelay - now.timeIntervalSince(first)))
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.firstPendingEvent = nil
            self.settleItem = nil
            let onSettled = self.onSettled
            DispatchQueue.main.async { onSettled() }
        }
        settleItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    @MainActor
    private func requestSettle() {
        queue.async { [weak self] in self?.scheduleSettle() }
    }
}
