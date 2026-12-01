import DocumentText
import FinderCoreFFI
import Foundation
import SwiftUI

final class IndexCoordinator: ObservableObject {
    /// Bump when extraction changes in a way that needs every file re-read. A higher version wipes
    /// the index once at launch and rebuilds it.
    static let contentExtractionVersion = 3
    /// Version of the index's fields. A lower stored value means the index on disk cannot be
    /// opened by this build (2: creation date and Date Added), so it is deleted and rebuilt.
    static let indexSchemaVersion = 2

    @Published var isIndexing = false
    @Published var status: String = "Idle"
    @Published var filesIndexed: Int = 0
    @Published var lastIndexDate: Date?
    @Published private(set) var samplingPolicy = ContentCoverageSettings.defaultSamplingPolicy()
    @Published private(set) var cloudPlaceholders: Set<String> = []
    @Published private(set) var currentPhase: IndexPhase?
    @Published private(set) var quarantinedPaths: [String] = []

    private var task: Task<Void, Never>?
    private let indexDirectory: URL
    private let defaults = UserDefaults.standard
    private let lastIndexDefaultsKey = "indexCoordinator.lastIndexDate"
    private let legacyBucketProgressKey = "indexCoordinator.bucketProgress"
    private let scheduleEnabledKey = "indexCoordinator.scheduleWindowEnabled"
    private let extractionVersionKey = "indexCoordinator.contentExtractionVersion"
    private let schemaVersionKey = "indexCoordinator.indexSchemaVersion"
    private let needsBackfillKey = "indexCoordinator.needsBackfill"
    /// Set when an extractor upgrade rebuilt the index; cleared per record file once it has been
    /// read (and so version-filtered) or reset. The combined key is from an unreleased build.
    private let legacySidecarResetPendingKey = "indexCoordinator.sidecarResetPending"
    private let quarantineResetPendingKey = "indexCoordinator.quarantineResetPending"
    private let slowParsesResetPendingKey = "indexCoordinator.slowParsesResetPending"
    private let autoIndexInterval: TimeInterval = 60
    private let backfillCooldown: TimeInterval = 600
    private var lastAutoIndexAttempt: Date?
    private var lastIncompleteBackfill: Date?
    private let scheduleQueue = DispatchQueue(label: "app.quietclerk.scheduleQueue")
    private var scheduledWorkItem: DispatchWorkItem?
    /// Identifies the pending night-time run; changes whenever it is cancelled or replaced.
    private var scheduleID = 0
    /// Folders added since their last successful quick pass, oldest first. Runs index them before
    /// every other folder, and their quick pass lists every file. Guarded by `indexLock`.
    private var priorityRoots: [URL] = []
    /// Files whose text the quick pass reads per folder, newest first, from the last 90 days.
    private let quickContentLimit = 500
    /// Names written per locked section while a folder is listed.
    private let nameBatchSize = 200
    /// What the folder watcher reported and no committed pass has covered yet. Guarded by
    /// `indexLock`.
    private var changeLedger = ChangeLedger()
    /// Entries a targeted pass may handle; beyond this a full run takes over.
    private let changeBudget = 5_000
    /// Main actor only. While set, the watcher's work waits for a change recorded after this
    /// sequence (or for `drainRetry`): set by the user's Cancel and after a failed pass.
    private var drainHold: UInt64?
    private var drainRetry: DispatchWorkItem?
    /// Main actor only. When an owed full listing last started, so a folder that never lists
    /// completely does not cause back-to-back full runs, and the wake-up for the next one.
    private var lastOwedFullRun: Date?
    private var owedRunWake: DispatchWorkItem?
    /// Main actor only. Wait between owed full listings; doubles (to 6 hours) each time one
    /// ends without covering every folder, so a folder that never lists fully can't keep
    /// QuietClerk busy.
    private var owedRunCooldown: TimeInterval = 600
    /// Supplies the saved folders when the watcher's work is drained; set by `AppDelegate`.
    var savedFolders: (@MainActor () -> [URL])?
    /// Identifies the folder listing whose progress the status line may show; changes when a
    /// listing starts or ends, so a late progress update cannot overwrite a newer status.
    /// Guarded by `indexLock`.
    private var listingID = 0

    // Everything that touches the Tantivy index, the retry ledger or the quarantine holds
    // `indexLock`. `generation` changes on cancel, on every new run, and on reset/rebuild/wipe; a
    // run that finds its token outdated writes, commits and publishes nothing more.
    private let indexLock = NSLock()
    private var generation = 0
    private let retryLedger: RetryLedger
    private let quarantine: Quarantine
    /// PDF versions that ran out of time once; a second timeout quarantines them.
    private let slowParses: Quarantine
    private let extractionClient = ExtractionClient()

    /// Largest document handed to the extraction helper.
    private let documentLimits = DocumentTextLimits()

    @Published var scheduleWindowEnabled: Bool = false {
        didSet {
            defaults.set(scheduleWindowEnabled, forKey: scheduleEnabledKey)
            if !scheduleWindowEnabled {
                cancelScheduledRun()
                // Work that was waiting for the night run is drained now.
                DispatchQueue.main.async { [weak self] in self?.requestDrain() }
            }
        }
    }
    @Published private(set) var nextScheduledRun: Date?

    enum IndexMode {
        case incremental
        case full
    }

    enum IndexPhase {
        case initial      // Fast: names, then the newest recent files' text
        case background   // Slow: every file, runs in background
        case changes      // Files the folder watcher reported as changed
    }

    private enum RecencyBucket: Int, CaseIterable {
        case last3Months
        case last6Months
        case last12Months
        case older

        static let secondsInDay: TimeInterval = 24 * 60 * 60

        static func bucket(for age: TimeInterval) -> RecencyBucket {
            if age <= 90 * secondsInDay {
                return .last3Months
            } else if age <= 180 * secondsInDay {
                return .last6Months
            } else if age <= 365 * secondsInDay {
                return .last12Months
            } else {
                return .older
            }
        }

        var startStatus: String {
            switch self {
            case .last3Months: return "Indexing last 90 days…"
            case .last6Months: return "Indexing last 6 months…"
            case .last12Months: return "Indexing last 12 months…"
            case .older: return "Indexing older files…"
            }
        }
    }

    private struct PendingFile {
        let url: URL
        let size: Int64
        let modificationDate: Date
        /// Creation date and Date Added, seconds since 1970; nil when the file system has none.
        let createdAt: Int64?
        let addedAt: Int64?
    }

    /// What reading a file produced, before it is written to the index.
    private enum FileOutcome {
        /// Index this text.
        case content(String)
        /// Index the name only; the text question is settled for this version of the file.
        case nameOnly
        /// Index the name only and try the text again on a later pass.
        case retryLater
        /// The run was cancelled while reading; write nothing.
        case abandoned
    }

    /// Mutable totals for one pass, shared by its roots.
    private final class RunState: @unchecked Sendable {
        var summary = IndexRunSummary()
        var processed = 0
        /// Files that got a name-only, text-pending entry while their folder was listed.
        var namesAdded = 0
        var lastCommit = Date()
    }

    init() {
        NSLog("[IndexCoordinator] Initializing")
        indexDirectory = IndexCoordinator.defaultIndexDirectory()
        let support = indexDirectory.deletingLastPathComponent()
        retryLedger = RetryLedger(fileURL: support.appendingPathComponent("Retry.json"))
        quarantine = Quarantine(
            fileURL: support.appendingPathComponent("Quarantine.json"),
            extractionVersion: Self.contentExtractionVersion)
        slowParses = Quarantine(
            fileURL: support.appendingPathComponent("SlowParses.json"),
            extractionVersion: Self.contentExtractionVersion)
        // Slow-parse strikes are only hints; an unreadable record is reset rather than left to
        // block promotion forever (at worst a slow PDF gets one more attempt).
        if slowParses.loadFailed { try? slowParses.reset() }
        defaults.removeObject(forKey: legacyBucketProgressKey)

        // The extraction-version check runs before the index is first opened. An unreadable retry
        // ledger also forces a rebuild: which name-only entries still need their text is unknown.
        let versionChanged = defaults.integer(forKey: extractionVersionKey) < Self.contentExtractionVersion
        let schemaChanged = defaults.integer(forKey: schemaVersionKey) < Self.indexSchemaVersion
        if versionChanged || schemaChanged || retryLedger.loadFailed {
            NSLog("[IndexCoordinator] Rebuilding the index (extraction changed: %d, schema changed: %d, retry ledger unreadable: %d)",
                  versionChanged, schemaChanged, retryLedger.loadFailed)
            // Records keyed by an old extractor (quarantine, slow PDFs) do not carry over; when only
            // the retry ledger was unreadable they are still valid and are kept.
            let wiped = wipeIndexFiles()
            if wiped && versionChanged {
                // Old records are filtered by extractor version when loaded; only an unreadable
                // record file needs a reset. A failed reset is not fatal: the replacement index
                // still opens, and the reset is retried at the next launch.
                defaults.set(true, forKey: quarantineResetPendingKey)
                defaults.set(true, forKey: slowParsesResetPendingKey)
            }
            // Both versions are recorded only once the replacement opens; until then the next launch
            // retries. A schema-only change leaves the quarantine records alone: they describe files,
            // not the index layout.
            if wiped && openIndex() {
                defaults.set(Self.contentExtractionVersion, forKey: extractionVersionKey)
                defaults.set(Self.indexSchemaVersion, forKey: schemaVersionKey)
            } else {
                NSLog("[IndexCoordinator] Index migration failed; will retry at next launch")
            }
        } else if !openIndex() {
            NSLog("[IndexCoordinator] Failed to open the index")
        }
        if defaults.bool(forKey: legacySidecarResetPendingKey) {
            defaults.set(true, forKey: quarantineResetPendingKey)
            defaults.set(true, forKey: slowParsesResetPendingKey)
            defaults.removeObject(forKey: legacySidecarResetPendingKey)
        }
        // Each record file is settled on its own. Once it has been read, its old-version records
        // were filtered out and anything left was written since the rebuild, so it is never reset
        // later. While it is unreadable it refuses every save, so a reset cannot lose newer
        // records; until the reset succeeds the flag stays and it is tried again next launch.
        for (records, key) in [(quarantine, quarantineResetPendingKey), (slowParses, slowParsesResetPendingKey)]
        where defaults.bool(forKey: key) {
            if !records.loadFailed || (try? records.reset()) != nil {
                defaults.removeObject(forKey: key)
            } else {
                NSLog("[IndexCoordinator] Quarantine records could not be reset; will retry at next launch")
            }
        }

        quarantinedPaths = quarantine.entries.keys.sorted()
        if let storedDate = defaults.object(forKey: lastIndexDefaultsKey) as? Date {
            lastIndexDate = storedDate
        }
        scheduleWindowEnabled = defaults.bool(forKey: scheduleEnabledKey)
    }

    static func defaultIndexDirectory() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        return base.appendingPathComponent("QuietClerk/Index", isDirectory: true)
    }

    var indexDirectoryURL: URL { indexDirectory }

    /// True until a complete pass has rebuilt an empty or wiped index.
    var needsBackfill: Bool {
        get { defaults.bool(forKey: needsBackfillKey) }
        set { defaults.set(newValue, forKey: needsBackfillKey) }
    }

    func applySamplingPolicy(_ policy: ContentSamplingPolicy) {
        samplingPolicy = policy
    }

    // MARK: - Search

    /// Runs a search while holding the index lock, so it never overlaps a close or reopen.
    /// Returns the generation it ran against; callers drop results whose generation is stale.
    func search(
        _ term: String, scope: FinderCore.Scope, roots: [String], limit: Int32,
        sort: FinderCore.Sort, ascending: Bool = false
    ) -> (generation: Int, result: Result<[FinderCore.Hit], FinderCore.SearchError>) {
        indexLock.lock()
        defer { indexLock.unlock() }
        let result = FinderCore.search(
            term, scope: scope, roots: roots, limit: limit, sort: sort, ascending: ascending)
        return (generation, result)
    }

    /// The current index generation; displayed results from an older one are stale.
    var indexGeneration: Int {
        indexLock.lock()
        defer { indexLock.unlock() }
        return generation
    }

    // MARK: - Runs

    func startIndexing(roots: [URL], mode: IndexMode = .incremental, phase: IndexPhase = .initial, scheduled: Bool = false) {
        startIndexing(roots: roots, phase: phase, scheduled: scheduled, token: nil)
    }

    private func startIndexing(roots: [URL], phase: IndexPhase, scheduled: Bool, token existing: Int?) {
        guard !roots.isEmpty else {
            NSLog("[Index] startIndexing called with empty roots")
            return
        }

        if phase == .initial {
            cancel()  // Cancel any existing tasks when starting fresh
        }

        if scheduleWindowEnabled && !scheduled && phase == .initial && !needsBackfill {
            if scheduleIndexingIfNeeded(roots: roots) {
                return
            }
        }

        let token = existing ?? bumpGeneration()
        isIndexing = true
        currentPhase = phase

        if phase == .initial {
            status = "Indexing recent files (quick)…"
            filesIndexed = 0
        } else {
            status = "Indexing older files in background…"
        }

        let policy = samplingPolicy
        let priority: TaskPriority = phase == .initial ? .userInitiated : .background

        task = Task.detached(priority: priority) { [weak self] in
            guard let self else { return }
            let startTime = Date()

            let sortedRoots = self.orderedRoots(roots)
            // An empty or wiped index gets every name in its quick pass, like a new folder.
            let backfilling = self.needsBackfill
            // A complete background listing covers every change recorded before it began.
            let ledgerStart = self.ledgerSequence()

            let run = RunState()
            for root in sortedRoots {
                if !self.isCurrent(token) { break }
                let failuresBefore = (run.summary.commitFailures, run.summary.writeFailures, run.summary.ledgerFailures)
                let fullListing = phase == .background || backfilling || self.isPriorityRoot(root)
                let (outcome, quickPassDone) = await self.indexRoot(
                    root, run: run, policy: policy, phase: phase, fullListing: fullListing, token: token)
                run.summary.roots.append(outcome)
                let failuresAfter = (run.summary.commitFailures, run.summary.writeFailures, run.summary.ledgerFailures)
                if phase == .initial, quickPassDone, failuresBefore == failuresAfter {
                    self.retirePriorityRoot(root, token: token)
                }
            }
            if !self.isCurrent(token) { run.summary.cancelled = true }
            self.commit(token: token, run: run)

            let summary = run.summary
            let processed = run.processed
            let namesAdded = run.namesAdded
            await MainActor.run {
                // A cancelled or superseded run publishes nothing; cancel() already set the status.
                guard self.isCurrent(token, ignoringTaskCancellation: true), !summary.cancelled else { return }
                let elapsed = Date().timeIntervalSince(startTime)
                if phase == .initial {
                    self.status = processed == 0 && namesAdded == 0
                        ? String(format: "Recent files up to date (%.1fs)", elapsed)
                        : String(format: "Listed %d new names, read %d recent files (%.1fs)",
                                 namesAdded, processed, elapsed)
                    self.filesIndexed = processed
                    NSLog("[Index] Initial phase complete, starting background indexing")
                    self.startIndexing(roots: roots, phase: .background, scheduled: scheduled, token: token)
                    return
                }
                self.isIndexing = false
                self.currentPhase = nil
                self.filesIndexed = processed
                self.finishBackgroundRun(summary: summary, processed: processed, elapsed: elapsed)
                // The run covered the watcher's work only if it listed every folder saved now (a
                // night run keeps the folder list it was scheduled with).
                let runKeys = Set(roots.map(folderPathKey))
                let coversSaved = (self.savedFolders?() ?? []).allSatisfy { runKeys.contains(folderPathKey($0)) }
                let covered = summary.listedEverything && coversSaved
                self.indexLock.lock()
                if covered {
                    self.changeLedger.fullRunCompleted(startedAt: ledgerStart)
                }
                let stillOwed = self.changeLedger.rescanOwedSince != nil
                self.indexLock.unlock()
                if covered {
                    self.owedRunCooldown = 600
                } else if stillOwed {
                    // This run was the attempt: the next one waits out the (longer) cooldown.
                    self.owedRunCooldown = Swift.min(self.owedRunCooldown * 2, 6 * 3600)
                    self.lastOwedFullRun = Date()
                }
                self.requestDrain()
            }
        }
    }

    @MainActor
    private func finishBackgroundRun(summary: IndexRunSummary, processed: Int, elapsed: TimeInterval) {
        let completionDate = Date()
        lastIndexDate = completionDate
        defaults.set(completionDate, forKey: lastIndexDefaultsKey)

        if summary.isComplete {
            needsBackfill = false
            lastIncompleteBackfill = nil
            status = processed == 0
                ? "Index fully up to date"
                : String(format: "Indexed %d total files (%.1fs)", processed, elapsed)
            return
        }
        if needsBackfill { lastIncompleteBackfill = completionDate }
        if let blocked = summary.blockingRoot {
            status = "Can't fully read \((blocked as NSString).lastPathComponent); will retry"
        } else if summary.readFailures > 0 {
            status = "Some files couldn't be read; will retry"
        } else if summary.helperUnavailable {
            status = "Document text is unavailable right now; will retry"
        } else {
            status = "Some files couldn't be indexed; will retry"
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        // One locked section: after the bump no stale run can write, and no new run can stage
        // writes before the stopped run's are discarded. A stopped run may also have saved a
        // quarantine entry whose list update it can no longer publish; this read is final until
        // the next run.
        indexLock.lock()
        generation += 1
        abandonStagedWritesLocked()
        let quarantined = quarantine.entries.keys.sorted()
        indexLock.unlock()
        quarantinedPaths = quarantined
        if isIndexing {
            isIndexing = false
            currentPhase = nil
            status = "Indexing cancelled."
        }
        cancelScheduledRun()
    }

    /// The Cancel button: stops the run, and the watcher's pending work waits for a new change.
    @MainActor
    func userCancel() {
        cancel()
        drainRetry?.cancel()
        drainRetry = nil
        drainHold = ledgerSequence()
    }

    /// A folder was added: index now, ignoring the throttle, the night-time window and the
    /// incomplete-backfill cooldown, with the new folders first. A run in progress restarts with
    /// every saved folder; files it already indexed are unchanged, so the new run skips them.
    @MainActor
    func indexAfterLocationsAdded(roots: [URL], added: [URL]) {
        guard !roots.isEmpty else { return }
        indexLock.lock()
        for url in added {
            let key = folderPathKey(url)
            if !priorityRoots.contains(where: { folderPathKey($0) == key }) { priorityRoots.append(url) }
        }
        indexLock.unlock()
        lastAutoIndexAttempt = Date()
        startIndexing(roots: roots, mode: .incremental, scheduled: true)
    }

    /// A folder was removed without erasing the index. A run in progress, or a pending night-time
    /// run, still holds the old folder list, so it is replaced with `remaining`.
    @MainActor
    func locationsRemoved(remaining: [URL]) {
        prunePriorityRoots(keeping: remaining)

        if isIndexing {
            if remaining.isEmpty {
                cancel()
            } else {
                // A run was already allowed, so the replacement is not deferred to the night.
                startIndexing(roots: remaining, mode: .incremental, scheduled: true)
            }
        } else if scheduleQueue.sync(execute: { scheduledWorkItem != nil }) {
            cancelScheduledRun()
            if remaining.isEmpty {
                status = "Idle"
            } else if !scheduleIndexingIfNeeded(roots: remaining) {
                // Inside the night-time window, run now instead.
                startIndexing(roots: remaining, mode: .incremental, scheduled: true)
            }
        }
    }

    /// Drops priority folders that are no longer saved. Called on every removal, including the
    /// erase-now path, which rebuilds instead of calling `locationsRemoved`.
    @MainActor
    func prunePriorityRoots(keeping remaining: [URL]) {
        let keys = Set(remaining.map(folderPathKey))
        indexLock.lock()
        priorityRoots.removeAll { !keys.contains(folderPathKey($0)) }
        indexLock.unlock()
    }

    /// Roots in run order: folders added since their last quick pass (oldest first), then
    /// Documents, so recent important files are searchable sooner, then by path. Read-only: a
    /// superseded run must not change the shared list; removals prune it in `locationsRemoved`.
    private func orderedRoots(_ roots: [URL]) -> [URL] {
        indexLock.lock()
        let priorityKeys = priorityRoots.map(folderPathKey)
        indexLock.unlock()

        func rank(_ url: URL) -> Int { priorityKeys.firstIndex(of: folderPathKey(url)) ?? Int.max }
        return roots.sorted { lhs, rhs in
            let lhsRank = rank(lhs), rhsRank = rank(rhs)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            let lhsIsDocuments = lhs.lastPathComponent == "Documents"
            let rhsIsDocuments = rhs.lastPathComponent == "Documents"
            if lhsIsDocuments != rhsIsDocuments {
                return lhsIsDocuments
            }
            return lhs.path < rhs.path
        }
    }

    // MARK: - Watched changes

    private func ledgerSequence() -> UInt64 {
        indexLock.lock()
        defer { indexLock.unlock() }
        return changeLedger.sequence
    }

    /// Called by the folder watcher, on its own queue.
    func recordChanges(_ changes: [(String, ChangeLedger.Kind)], rescanAll: Bool) {
        indexLock.lock()
        defer { indexLock.unlock() }
        for (path, kind) in changes { changeLedger.record(path, kind: kind) }
        if rescanAll { changeLedger.recordRescanAll() }
    }

    private static func watchedPaths(for folders: [URL]) -> WatchedPaths {
        WatchedPaths(roots: folders.map {
            WatchedPaths.Root(listed: $0.path, resolved: $0.resolvingSymlinksInPath().path)
        })
    }

    /// Indexes what the watcher recorded, unless a run is going (its end drains), the work waits
    /// on `drainHold`, or there is none. An owed full listing starts a normal run (at most every
    /// 10 minutes); otherwise a targeted pass handles the recorded files and folders.
    @MainActor
    func requestDrain() {
        guard !isIndexing, let folders = savedFolders?(), !folders.isEmpty else { return }
        let watched = Self.watchedPaths(for: folders)
        indexLock.lock()
        // Work outside every saved folder is dropped; a folder event that contains saved folders
        // becomes one for each of them.
        changeLedger.retain(
            where: { watched.map(eventPath: $0) != nil },
            covered: { watched.folders(inside: $0) })
        let ticket = changeLedger.take()
        indexLock.unlock()
        guard let ticket else { return }
        if let hold = drainHold, ticket.sequence <= hold { return }
        drainHold = nil
        drainRetry?.cancel()
        drainRetry = nil

        if ticket.rescanOwed {
            let sinceLast = lastOwedFullRun.map { Date().timeIntervalSince($0) } ?? .infinity
            if scheduleQueue.sync(execute: { scheduledWorkItem != nil }) {
                // A night-time run is already pending; it lists everything.
            } else if sinceLast > owedRunCooldown {
                NSLog("[Watch] Changes can't be placed; listing every folder")
                startIndexing(roots: folders, mode: .incremental)
                if isIndexing {
                    lastOwedFullRun = Date()
                    return
                }
                // Deferred to the night window: handle the files and folders known now.
            } else {
                // Recently tried: come back when the cooldown ends.
                owedRunWake?.cancel()
                let wake = DispatchWorkItem { [weak self] in self?.requestDrain() }
                owedRunWake = wake
                DispatchQueue.main.asyncAfter(deadline: .now() + (owedRunCooldown - sinceLast) + 1, execute: wake)
            }
        }
        guard !ticket.files.isEmpty || !ticket.trees.isEmpty else { return }
        startChangesPass(ticket, folders: folders)
    }

    @MainActor
    private func holdDrain(retryAfter delay: TimeInterval, sequence: UInt64) {
        drainHold = sequence
        drainRetry?.cancel()
        let retry = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.drainHold = nil
            self.requestDrain()
        }
        drainRetry = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
    }

    private enum ChangesOutcome {
        case done(names: Int, texts: Int, removed: Int)
        /// More than `changeBudget` entries: a full listing is owed instead.
        case overflow
        /// Something could not be read or saved; the work stays recorded.
        case failed
        /// Stopped or superseded.
        case abandoned
    }

    @MainActor
    private func startChangesPass(_ ticket: ChangeLedger.Ticket, folders: [URL]) {
        let token = bumpGeneration()
        isIndexing = true
        currentPhase = .changes
        status = "Updating changed files…"
        let policy = samplingPolicy
        task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let outcome = await self.runChangesPass(ticket, folders: folders, policy: policy, token: token)
            await MainActor.run {
                // Superseded or stopped: whoever replaced this pass drains when it ends.
                guard self.isCurrent(token, ignoringTaskCancellation: true) else { return }
                self.isIndexing = false
                self.currentPhase = nil
                switch outcome {
                case .done(let names, let texts, let removed):
                    self.indexLock.lock()
                    self.changeLedger.complete(ticket)
                    self.indexLock.unlock()
                    let changed = Swift.max(names, texts) + removed
                    self.status = changed == 0
                        ? "Changes up to date"
                        : "Updated \(changed) changed file\(changed == 1 ? "" : "s")"
                    NSLog("[Watch] Indexed %d new names, %d texts, removed %d", names, texts, removed)
                    self.requestDrain()
                case .overflow:
                    // Too much for a targeted pass: the owed full listing takes this work over,
                    // so the same ticket can't come back as another targeted pass.
                    self.indexLock.lock()
                    self.changeLedger.complete(ticket)
                    self.changeLedger.recordRescanAll()
                    self.indexLock.unlock()
                    self.requestDrain()
                case .failed:
                    self.status = "Some changed files couldn't be indexed; will retry"
                    self.holdDrain(retryAfter: 60, sequence: ticket.sequence)
                case .abandoned:
                    break
                }
            }
        }
    }

    private enum RemovalReason {
        /// The path no longer exists.
        case gone
        /// A file's path is now a folder.
        case replacedByFolder
    }

    /// One saved folder's share of a targeted pass.
    private struct FolderChanges {
        let root: String
        var pending: [PendingFile] = []
        /// Removal candidates by path bytes, each once.
        var removals: [[UInt8]: (String, RemovalReason)] = [:]
        /// Index rows under this folder, by bytes, when already read.
        var indexed: Set<[UInt8]>?

        mutating func remove(_ path: String, _ reason: RemovalReason) {
            removals[Array(path.utf8)] = (path, reason)
        }
    }

    /// The targeted pass: gather every folder's work, commit the names of all new files, read
    /// text, then remove what is gone.
    private func runChangesPass(
        _ ticket: ChangeLedger.Ticket, folders: [URL], policy: ContentSamplingPolicy, token: Int
    ) async -> ChangesOutcome {
        let watched = Self.watchedPaths(for: folders)
        let keys: [URLResourceKey] = [
            .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .addedToDirectoryDateKey,
        ]
        let run = RunState()
        var budget = changeBudget
        var failed = false

        // Map onto saved folders, in each folder's listed spelling, each path once (by bytes).
        var trees: [String: [String]] = [:]
        var files: [String: [String]] = [:]
        var queued = Set<[UInt8]>()
        func queue(_ path: String, in root: String, asTree: Bool) {
            guard queued.insert(Array(((asTree ? "T" : "F") + path).utf8)).inserted else { return }
            if asTree { trees[root, default: []].append(path) } else { files[root, default: []].append(path) }
        }
        // Every saved folder a change is inside gets it (overlapping folders listed under
        // different spellings index the same file under each).
        for raw in ticket.trees {
            for match in watched.mapAll(eventPath: raw) {
                // A saved folder inside this one that the outer folder's walk skips (it is hidden
                // from that folder's view) is listed as its own folder.
                for inner in watched.folders(inside: match.path)
                where inner != match.root && WatchedPaths.isHidden(path: inner, under: match.root) {
                    queue(inner, in: inner, asTree: true)
                }
                guard !WatchedPaths.isHidden(path: match.path, under: match.root) else { continue }
                queue(match.path, in: match.root, asTree: true)
            }
        }
        for raw in ticket.files {
            for match in watched.mapAll(eventPath: raw)
            where !WatchedPaths.isHidden(path: match.path, under: match.root) {
                queue(match.path, in: match.root, asTree: false)
            }
        }

        // Security scope for every folder with work, held through all phases.
        var scoped: [URL] = []
        defer { for folder in scoped { folder.stopAccessingSecurityScopedResource() } }
        var work: [FolderChanges] = []

        // Phase 1: gather.
        for folder in folders {
            let root = folder.path
            let rootFiles = files[root] ?? []
            var listTrees = trees[root] ?? []
            guard !rootFiles.isEmpty || !listTrees.isEmpty else { continue }
            guard folder.startAccessingSecurityScopedResource() else { failed = true; continue }
            scoped.append(folder)
            var changes = FolderChanges(root: root)

            for path in rootFiles {
                if !isCurrent(token) { return .abandoned }
                budget -= 1
                if budget < 0 { return .overflow }
                // Checked by listing the parent, so a case-only rename counts the old spelling gone.
                if path != root, FileReader.isGone(path, under: root) {
                    changes.remove(path, .gone)
                    continue
                }
                let url = URL(fileURLWithPath: path)
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                    failed = true
                    continue
                }
                if values.isDirectory == true {
                    // A file replaced by a folder: listed below, which also drops the file's row.
                    if !listTrees.contains(where: { Array($0.utf8) == Array(path.utf8) }) { listTrees.append(path) }
                    continue
                }
                changes.pending.append(Self.pendingFile(url, values))
            }

            for tree in listTrees {
                if !isCurrent(token) { return .abandoned }
                budget -= 1
                if budget < 0 { return .overflow }
                func sweep(seen: Set<String>) -> ChangesOutcome? {
                    guard let found = vanishedCandidates(
                        root: root, scope: tree, seen: seen, limit: budget, run: run, token: token)
                    else { return isCurrent(token) ? .failed : .abandoned }
                    guard let candidates = found.paths else { return .overflow }
                    budget -= candidates.count
                    for (path, reason) in candidates { changes.remove(path, reason) }
                    changes.indexed = (changes.indexed ?? []).union(found.indexed)
                    return nil
                }
                if tree != root, FileReader.isGone(tree, under: root) {
                    // The folder (or file) went away: it and everything indexed under it go.
                    changes.remove(tree, .gone)
                    if let stop = sweep(seen: []) { return stop }
                    continue
                }
                guard let treeValues = try? URL(fileURLWithPath: tree).resourceValues(forKeys: Set(keys)) else {
                    failed = true
                    continue
                }
                if treeValues.isDirectory != true {
                    // A folder replaced by a file: index the file and sweep what was inside.
                    changes.pending.append(Self.pendingFile(URL(fileURLWithPath: tree), treeValues))
                    if let stop = sweep(seen: [tree]) { return stop }
                    continue
                }
                if tree != root {
                    // A file replaced by this folder leaves a row at the folder's own path.
                    changes.remove(tree, .replacedByFolder)
                }
                var seen = Set<String>()
                var listFailed = false
                guard let enumerator = FileManager.default.enumerator(
                    at: URL(fileURLWithPath: tree, isDirectory: true), includingPropertiesForKeys: keys,
                    options: [.skipsHiddenFiles],
                    errorHandler: { url, error in
                        NSLog("[Watch] Could not read %@: %@", url.path, error.localizedDescription)
                        listFailed = true
                        return true
                    })
                else { failed = true; continue }
                while let entry = enumerator.nextObject() as? URL {
                    if Task.isCancelled { return .abandoned }
                    budget -= 1
                    if budget < 0 { return .overflow }
                    guard let values = try? entry.resourceValues(forKeys: Set(keys)) else {
                        listFailed = true
                        continue
                    }
                    if values.isDirectory == true { continue }
                    seen.insert(entry.path)
                    changes.pending.append(Self.pendingFile(entry, values))
                }
                if listFailed {
                    // Without a complete listing, removals under this folder can't be trusted.
                    failed = true
                    continue
                }
                seen.insert(tree)
                if let stop = sweep(seen: seen) { return stop }
            }
            work.append(changes)
        }

        // Phase 2: names for every folder, committed, before any text is read.
        let allPending = work.flatMap(\.pending)
        var batch: [FinderCore.FileMeta] = []
        for (index, file) in allPending.enumerated() {
            batch.append(Self.nameMeta(file))
            guard batch.count == nameBatchSize || index == allPending.count - 1 else { continue }
            let result: (added: Int, failed: Int)? = locked(token) {
                var added = 0
                var failedCount = 0
                for meta in batch {
                    switch FinderCore.addNameIfAbsent(meta: meta) {
                    case .some(true): added += 1
                    case .some(false): break
                    case .none: failedCount += 1
                    }
                }
                return (added, failedCount)
            }
            batch.removeAll(keepingCapacity: true)
            guard let result else { return .abandoned }
            if result.failed > 0 { failed = true }
            run.namesAdded += result.added
        }
        if run.namesAdded > 0, !commit(token: token, run: run) {
            return isCurrent(token) ? .failed : .abandoned
        }

        // Phase 3: text, through the same path as a full run.
        for file in allPending {
            if !isCurrent(token) { return .abandoned }
            _ = await process(file, run: run, policy: policy, token: token)
        }

        // Phase 4: removals.
        var removedCount = 0
        for changes in work where !changes.removals.isEmpty {
            if !isCurrent(token) { return .abandoned }
            var indexed = changes.indexed ?? []
            // Direct file events carry no listing: read this folder's rows once to tell an
            // indexed file from one the index never had (an editor's temporary file).
            if changes.removals.keys.contains(where: { !indexed.contains($0) }) {
                let rows: [String]?? = locked(token) { FinderCore.indexedPaths(under: changes.root) }
                guard let rows else { return .abandoned }
                guard let rows else { return .failed }
                indexed = Set(rows.map { Array($0.utf8) })
            }
            guard let removed = removeCandidates(
                Array(changes.removals.values), indexed: indexed, root: changes.root, run: run, token: token)
            else { return isCurrent(token) ? .failed : .abandoned }
            removedCount += removed
        }

        if !isCurrent(token) { return .abandoned }
        guard commit(token: token, run: run) else { return isCurrent(token) ? .failed : .abandoned }
        let summary = run.summary
        if failed || summary.writeFailures > 0 || summary.commitFailures > 0 || summary.ledgerFailures > 0 {
            return .failed
        }
        // Read failures and unavailable text are already retried through the retry ledger.
        return .done(names: run.namesAdded, texts: run.processed, removed: removedCount)
    }

    private static func pendingFile(_ url: URL, _ values: URLResourceValues) -> PendingFile {
        PendingFile(
            url: url,
            size: Int64(values.fileSize ?? 0),
            modificationDate: values.contentModificationDate ?? Date(),
            createdAt: values.creationDate.map { Int64($0.timeIntervalSince1970.rounded(.down)) },
            addedAt: values.addedToDirectoryDate.map { Int64($0.timeIntervalSince1970.rounded(.down)) })
    }

    private static func nameMeta(_ file: PendingFile) -> FinderCore.FileMeta {
        FinderCore.FileMeta(
            path: file.url.path,
            name: file.url.lastPathComponent,
            ext: file.url.pathExtension.isEmpty ? nil : file.url.pathExtension,
            modifiedAt: Int64(file.modificationDate.timeIntervalSince1970),
            size: UInt64(Swift.max(file.size, 0)),
            inode: 0,
            dev: 0,
            createdAt: file.createdAt,
            addedAt: file.addedAt)
    }

    /// Starts a listing for `token`'s run; nil when that run is no longer current, so a stopped
    /// run cannot take over the status line from its replacement.
    private func beginListing(token: Int) -> Int? {
        locked(token) {
            listingID += 1
            return listingID
        }
    }

    /// Ends listing `id`, unless a newer listing has already started.
    private func endListing(_ id: Int?) {
        guard let id else { return }
        indexLock.lock()
        defer { indexLock.unlock() }
        if listingID == id { listingID += 1 }
    }

    private func isCurrentListing(_ id: Int?) -> Bool {
        guard let id else { return false }
        indexLock.lock()
        defer { indexLock.unlock() }
        return listingID == id
    }

    private func isPriorityRoot(_ root: URL) -> Bool {
        let key = folderPathKey(root)
        indexLock.lock()
        defer { indexLock.unlock() }
        return priorityRoots.contains { folderPathKey($0) == key }
    }

    /// Drops `root` from the priority folders after its quick pass, only while `token` is current.
    private func retirePriorityRoot(_ root: URL, token: Int) {
        let key = folderPathKey(root)
        _ = locked(token) {
            priorityRoots.removeAll { folderPathKey($0) == key }
        }
    }

    @MainActor
    func requestIncrementalIndexIfNeeded(roots: [URL]) {
        guard !roots.isEmpty, !isIndexing else { return }
        let now = Date()

        // An empty or wiped index is rebuilt right away, ignoring the throttle and the night-time
        // window, except within a cooldown after an incomplete attempt.
        if needsBackfill {
            let cooledDown = lastIncompleteBackfill.map { now.timeIntervalSince($0) > backfillCooldown } ?? true
            if cooledDown {
                lastAutoIndexAttempt = now
                startIndexing(roots: roots, mode: .incremental, scheduled: true)
            }
            // Within the cooldown, wait; manual rebuild and retry still work.
            return
        }

        if let lastAttempt = lastAutoIndexAttempt, now.timeIntervalSince(lastAttempt) < autoIndexInterval {
            return
        }
        lastAutoIndexAttempt = now

        if let lastRun = lastIndexDate, now.timeIntervalSince(lastRun) < autoIndexInterval {
            return
        }

        startIndexing(roots: roots, mode: .incremental)
    }

    private func cancelScheduledRun() {
        let id: Int = scheduleQueue.sync {
            scheduleID += 1
            scheduledWorkItem?.cancel()
            scheduledWorkItem = nil
            return scheduleID
        }
        Task { @MainActor in
            // A schedule made after this cancel keeps its date.
            guard self.scheduleQueue.sync(execute: { self.scheduleID == id }) else { return }
            nextScheduledRun = nil
        }
    }

    private func isWithinScheduleWindow(_ date: Date) -> Bool {
        let calendar = Calendar.current
        let components = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = components.hour, let minute = components.minute else { return false }
        let totalMinutes = hour * 60 + minute
        return totalMinutes >= 2 * 60 && totalMinutes < 4 * 60
    }

    private func nextScheduleDate(after date: Date) -> Date {
        let calendar = Calendar.current
        var comps = calendar.dateComponents([.year, .month, .day], from: date)
        comps.hour = 2
        comps.minute = 0
        comps.second = 0
        var next = calendar.date(from: comps) ?? date
        if next <= date {
            next = calendar.date(byAdding: .day, value: 1, to: next) ?? date
        }
        return next
    }

    private func scheduleIndexingIfNeeded(roots: [URL]) -> Bool {
        let now = Date()
        if isWithinScheduleWindow(now) {
            return false
        }

        let target = nextScheduleDate(after: now)
        cancelScheduledRun()

        // A fresh id, so the clear queued by the cancel above cannot erase this schedule's date.
        let id: Int = scheduleQueue.sync {
            scheduleID += 1
            return scheduleID
        }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                // A run cancelled or replaced after this item fired must not start.
                guard self.scheduleQueue.sync(execute: { () -> Bool in
                    guard self.scheduleID == id else { return false }
                    self.scheduledWorkItem = nil  // no longer pending
                    return true
                }) else { return }
                self.nextScheduledRun = nil
                self.startIndexing(roots: roots, mode: .incremental, scheduled: true)
            }
        }

        scheduleQueue.sync {
            scheduledWorkItem = workItem
        }

        Task { @MainActor in
            // A schedule cancelled or replaced before this runs must not show its time.
            guard self.scheduleQueue.sync(execute: { self.scheduleID == id }) else { return }
            nextScheduledRun = target
            let formatter = DateFormatter()
            formatter.timeStyle = .short
            formatter.dateStyle = .medium
            status = "Scheduled for \(formatter.string(from: target))"
        }

        let delay = target.timeIntervalSinceNow
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: workItem)
        return true
    }

    func isCloudPlaceholder(path: String) -> Bool {
        cloudPlaceholders.contains(path)
    }

    // MARK: - Index lifecycle (all under the lock)

    /// Starts a new generation and discards anything a superseded run staged, in one locked
    /// section, so the new run never commits the old run's writes.
    private func bumpGeneration() -> Int {
        indexLock.lock()
        defer { indexLock.unlock() }
        generation += 1
        abandonStagedWritesLocked()
        return generation
    }

    /// True while `token` is the current run. Takes the lock briefly.
    private func isCurrent(_ token: Int, ignoringTaskCancellation: Bool = false) -> Bool {
        if !ignoringTaskCancellation && Task.isCancelled { return false }
        indexLock.lock()
        defer { indexLock.unlock() }
        return generation == token
    }

    /// Runs `body` under the lock if `token` is still current; returns nil otherwise.
    private func locked<T>(_ token: Int, _ body: () -> T) -> T? {
        if Task.isCancelled { return nil }
        indexLock.lock()
        defer { indexLock.unlock() }
        guard generation == token else { return nil }
        return body()
    }

    /// Discards index writes and retry resolutions staged since the last commit. Called with
    /// `indexLock` held, right after the generation changed or a commit failed. If the writer
    /// cannot roll back, the index is closed (dropping the writer discards its staged work) and
    /// reopened from the last commit.
    private func abandonStagedWritesLocked() {
        retryLedger.discardPendingResolutions()
        guard !FinderCore.rollback() else { return }
        NSLog("[Index] Rollback failed; reopening the index from its last commit")
        FinderCore.close()
        if !openIndex() {
            NSLog("[Index] Failed to reopen the index after a failed rollback")
        }
    }

    private func openIndex() -> Bool {
        ensureIndexDirectoryExists()
        return FinderCore.initIndex(at: indexDirectory.path)
    }

    /// Deletes the index directory and then the retry ledger. If the directory cannot be removed,
    /// the ledger is kept: the old index may reopen, and its name-only entries still need retries.
    /// Callers hold the lock (or run in init).
    private func wipeIndexFiles() -> Bool {
        FinderCore.close()
        let fm = FileManager.default
        if fm.fileExists(atPath: indexDirectory.path) {
            do {
                try fm.removeItem(at: indexDirectory)
            } catch {
                NSLog("[Index] Failed to remove index directory: %@", error.localizedDescription)
                return false
            }
        }
        var ok = true
        do {
            try retryLedger.removeAll()
        } catch {
            NSLog("[Index] Failed to clear the retry ledger: %@", error.localizedDescription)
            ok = false
        }
        defaults.removeObject(forKey: lastIndexDefaultsKey)
        defaults.removeObject(forKey: legacyBucketProgressKey)
        needsBackfill = true
        return ok
    }

    /// Closes, deletes and reopens the index under the lock, invalidating any running pass.
    /// Returns false if the old index could not be removed or the new one did not open.
    private func replaceIndex(clearQuarantine: Bool) -> Bool {
        task?.cancel()
        task = nil
        indexLock.lock()
        generation += 1
        let wiped = wipeIndexFiles()
        var quarantineCleared = true
        if wiped && clearQuarantine {
            quarantineCleared = (try? quarantine.reset()) != nil && (try? slowParses.reset()) != nil
            if quarantineCleared {
                defaults.removeObject(forKey: quarantineResetPendingKey)
                defaults.removeObject(forKey: slowParsesResetPendingKey)
            }
        }
        let opened = openIndex()
        // A fresh index has this build's layout (and, once old records are cleared, its extractor),
        // so a launch-time migration that failed earlier does not wipe it again.
        if wiped && opened {
            defaults.set(Self.indexSchemaVersion, forKey: schemaVersionKey)
            if clearQuarantine && quarantineCleared {
                defaults.set(Self.contentExtractionVersion, forKey: extractionVersionKey)
            }
        }
        let remaining = quarantine.entries.keys.sorted()
        indexLock.unlock()
        if !wiped || !opened || !quarantineCleared {
            NSLog("[Index] Index reset incomplete (wiped: %d, opened: %d, quarantine cleared: %d)",
                  wiped, opened, quarantineCleared)
        }
        quarantinedPaths = remaining
        filesIndexed = 0
        lastIndexDate = nil
        lastIncompleteBackfill = nil
        isIndexing = false
        currentPhase = nil
        cloudPlaceholders.removeAll()
        cancelScheduledRun()
        return wiped && opened && quarantineCleared
    }

    func resetIndex() {
        status = replaceIndex(clearQuarantine: true)
            ? "Index reset"
            : "Couldn't reset the index. Quit and reopen QuietClerk, then try again."
    }

    /// Rebuild the index from scratch without showing "canceled" state
    func rebuildIndex(roots: [URL]) {
        guard replaceIndex(clearQuarantine: true) else {
            status = "Couldn't rebuild the index. Quit and reopen QuietClerk, then try again."
            return
        }
        startIndexing(roots: roots, mode: .full, scheduled: true)
    }

    /// Re-reads quarantined documents now. Each one's retry is saved before it leaves the
    /// quarantine, so a failure part-way leaves it quarantined rather than forgotten.
    func retryQuarantined(roots: [URL]) {
        // Stop the running pass first, so it cannot write or resolve these paths in between.
        task?.cancel()
        task = nil
        indexLock.lock()
        generation += 1
        abandonStagedWritesLocked()
        var queued: [String] = []
        for path in quarantine.entries.keys.sorted() {
            if (try? retryLedger.add(path)) != nil { queued.append(path) }
        }
        // Retried documents start without a slow-parse strike (also covers a strike whose removal
        // failed during promotion).
        for path in queued where slowParses.entries[path] != nil { try? slowParses.remove(path: path) }
        let removed = (try? quarantine.remove(paths: queued)) != nil
        let remaining = quarantine.entries.keys.sorted()
        indexLock.unlock()
        quarantinedPaths = remaining
        isIndexing = false
        currentPhase = nil
        lastIncompleteBackfill = nil
        if !queued.isEmpty {
            startIndexing(roots: roots, mode: .incremental, scheduled: true)
        }
        if !remaining.isEmpty || !removed {
            status = "Couldn't queue every quarantined file for retry."
        }
    }

    private func ensureIndexDirectoryExists() {
        do {
            try FileManager.default.createDirectory(at: indexDirectory, withIntermediateDirectories: true)
        } catch {
            NSLog("[Index] Failed to create index directory at %@: %@", indexDirectory.path, error.localizedDescription)
        }
    }

    // MARK: - Per file

    private func process(_ pending: PendingFile, run: RunState, policy: ContentSamplingPolicy, token: Int) async -> Bool {
        let url = pending.url
        let path = url.path
        // Cloud status is read here, per processed file, not while listing: each lookup is a
        // synchronous File Provider call, which made listing a synced folder several times slower.
        let cloudValues = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        let cloudPlaceholder = (cloudValues?.isUbiquitousItem ?? false)
            && (cloudValues?.ubiquitousItemDownloadingStatus ?? .notDownloaded) != .current
        // An unknown status (the lookup failed) leaves the badge as it was. The file is then read
        // as a local one; `FileReader` never downloads, so a cloud-only file is retried later.
        Task { @MainActor [weak self] in
            guard let self, cloudValues != nil, self.isCurrent(token, ignoringTaskCancellation: true) else { return }
            if cloudPlaceholder {
                self.cloudPlaceholders.insert(path)
            } else {
                self.cloudPlaceholders.remove(path)
            }
        }

        // One metadata snapshot (size, seconds and version token) describes this file version;
        // reads are checked against it, so bytes and records always belong to the same version.
        let lookup = FileStamp.lookup(path: path)
        var snapshot: FileStamp?
        switch lookup {
        case .stamp(let stamp):
            snapshot = stamp
        case .missing where !cloudPlaceholder:
            // Gone since it was listed: skip it (the next complete pass prunes any old entry).
            return false
        case .transientFailure:
            // Metadata could not be read right now: keep whatever the index has and retry.
            run.summary.readFailures += 1
            _ = locked(token) {
                if (try? retryLedger.add(path)) == nil { run.summary.ledgerFailures += 1 }
            }
            return false
        case .missing, .unopenable:
            snapshot = nil
        }
        let listed = FinderCore.FileMeta(
            path: path,
            name: url.lastPathComponent,
            ext: url.pathExtension.isEmpty ? nil : url.pathExtension,
            modifiedAt: snapshot?.modifiedSeconds ?? Int64(pending.modificationDate.timeIntervalSince1970),
            size: UInt64(max(snapshot?.size ?? pending.size, 0)),
            inode: 0,
            dev: 0,
            changeToken: snapshot?.token ?? 0,
            // The creation date comes from the same stat call as the version token, so a file
            // replaced since it was listed never gets the old file's date.
            createdAt: snapshot?.createdSeconds ?? (snapshot == nil ? pending.createdAt : nil),
            addedAt: pending.addedAt
        )

        // A path waiting for a retry is re-read even though its metadata has not changed.
        guard let state = locked(token, {
            (retryLedger.contains(path), FinderCore.shouldReindex(meta: listed))
        }) else { return false }
        let (inLedger, changed) = state
        guard inLedger || changed else { return false }
        // Date Added is re-read now, right after the version snapshot, rather than taken from the
        // listing; only files about to be written pay for the extra lookup.
        let meta = FinderCore.FileMeta(
            path: listed.path, name: listed.name, ext: listed.ext, modifiedAt: listed.modifiedAt,
            size: listed.size, inode: listed.inode, dev: listed.dev, changeToken: listed.changeToken,
            createdAt: listed.createdAt,
            addedAt: snapshot == nil ? pending.addedAt : Self.addedDate(of: url))

        let outcome: FileOutcome
        if cloudPlaceholder {
            outcome = .retryLater
        } else if lookup == .unopenable || snapshot?.isRegularFile == false {
            // A broken symlink, a symlink loop or a non-regular file (socket, FIFO): there is no
            // text to read, now or later, so it is settled by name.
            outcome = .nameOnly
        } else if let kind = DocumentText.kind(forPathExtension: url.pathExtension) {
            outcome = await documentOutcome(url: url, kind: kind, meta: meta, run: run, token: token)
        } else {
            outcome = plainTextOutcome(url: url, policy: policy, meta: meta, run: run)
        }

        let wrote: Bool? = locked(token) {
            write(outcome, meta: meta, inLedger: inLedger, changed: changed, run: run)
        }
        guard let wrote else { return false }
        if wrote {
            run.processed += 1
            if run.processed == 1 || run.processed % 500 == 0 {
                NSLog("[Index] Indexed %d files", run.processed)
            }
        }
        if Date().timeIntervalSince(run.lastCommit) > 2.0 {
            commit(token: token, run: run)
        }
        return wrote
    }

    private static func addedDate(of url: URL) -> Int64? {
        var fresh = URL(fileURLWithPath: url.path)
        fresh.removeAllCachedResourceValues()
        guard let date = try? fresh.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate
        else { return nil }
        return Int64(date.timeIntervalSince1970.rounded(.down))
    }

    private func documentOutcome(
        url: URL, kind: DocumentText.Kind, meta: FinderCore.FileMeta, run: RunState, token: Int
    ) async -> FileOutcome {
        let quarantined = locked(token) {
            quarantine.isQuarantined(
                path: meta.path, mtime: meta.modifiedAt, size: meta.size, changeToken: meta.changeToken)
        }
        guard let quarantined else { return .abandoned }
        if quarantined { return .nameOnly }

        let bytes: [UInt8]
        let (readResult, opened) = FileReader.readStamped(url, maxBytes: documentLimits.maxFileBytes)
        if case .dataless = readResult { return .retryLater }
        if case .transientFailure = readResult {
            run.summary.readFailures += 1
            return .retryLater
        }
        // Bytes, or a final answer about the file, count only for the version snapshotted; a file
        // that changed, vanished or was swapped meanwhile is retried on a later pass.
        guard matchesSnapshot(opened, meta) else { return .retryLater }
        switch readResult {
        case .bytes(let read): bytes = read
        case .permanentFailure: return .nameOnly
        case .dataless, .transientFailure: return .retryLater
        }
        // An emptied document has no text; its name-only write clears the old body.
        if bytes.isEmpty { return .nameOnly }

        switch await extractionClient.parse(bytes, kind: kind) {
        case .text(let text):
            releaseFromQuarantine(meta.path, token: token)
            return .content(text)
        case .noText:
            releaseFromQuarantine(meta.path, token: token)
            return .nameOnly
        case .timedOut:
            // First timeout of this version: retry later. Second: quarantine it (name only until
            // the file changes; Settings lists it with Retry), so a slow PDF cannot loop.
            let secondTime: Bool? = locked(token) {
                slowParses.isQuarantined(
                    path: meta.path, mtime: meta.modifiedAt, size: meta.size, changeToken: meta.changeToken)
            }
            guard let secondTime else { return .abandoned }
            if !secondTime {
                let saved: Bool? = locked(token) {
                    (try? slowParses.add(
                        path: meta.path, mtime: meta.modifiedAt, size: meta.size, changeToken: meta.changeToken)) != nil
                }
                // A first strike that cannot be saved keeps the retry and the pass incomplete.
                if saved == false { run.summary.ledgerFailures += 1 }
                return .retryLater
            }
            NSLog("[Index] Timed out twice; quarantining %@", url.lastPathComponent)
            let recorded: (saved: Bool, paths: [String])? = locked(token) {
                let saved = (try? quarantine.add(
                    path: meta.path, mtime: meta.modifiedAt, size: meta.size, changeToken: meta.changeToken)) != nil
                if saved { try? slowParses.remove(path: meta.path) }
                return (saved, quarantine.entries.keys.sorted())
            }
            guard let recorded else { return .abandoned }
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(token, ignoringTaskCancellation: true) else { return }
                self.quarantinedPaths = recorded.paths
            }
            if !recorded.saved { run.summary.ledgerFailures += 1 }  // keeps a retry and the pass incomplete
            return recorded.saved ? .nameOnly : .retryLater
        case .failed:
            NSLog("[Index] Extraction failed; quarantining %@", url.lastPathComponent)
            let recorded: (saved: Bool, paths: [String])? = locked(token) {
                let saved = (try? quarantine.add(
                    path: meta.path, mtime: meta.modifiedAt, size: meta.size, changeToken: meta.changeToken)) != nil
                if saved, slowParses.entries[meta.path] != nil { try? slowParses.remove(path: meta.path) }
                return (saved, quarantine.entries.keys.sorted())
            }
            guard let recorded else { return .abandoned }
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(token, ignoringTaskCancellation: true) else { return }
                self.quarantinedPaths = recorded.paths
            }
            // If the quarantine could not be saved, keep a durable retry instead.
            if !recorded.saved { run.summary.ledgerFailures += 1 }  // keeps a retry and the pass incomplete
            return recorded.saved ? .nameOnly : .retryLater
        case .unavailable:
            run.summary.helperUnavailable = true
            return .retryLater
        case .cancelled:
            return .abandoned
        }
    }

    /// A document that now parses (an edited file) leaves the quarantine and the Settings list.
    private func releaseFromQuarantine(_ path: String, token: Int) {
        let paths: [String]? = locked(token) {
            if slowParses.entries[path] != nil { try? slowParses.remove(path: path) }
            guard quarantine.entries[path] != nil else { return nil }
            try? quarantine.remove(path: path)
            return quarantine.entries.keys.sorted()
        } ?? nil
        guard let paths else { return }
        Task { @MainActor [weak self] in
            guard let self, self.isCurrent(token, ignoringTaskCancellation: true) else { return }
            self.quarantinedPaths = paths
        }
    }

    /// True when the opened file is the version described by `meta` (taken from the snapshot).
    private func matchesSnapshot(_ opened: FileStamp?, _ meta: FinderCore.FileMeta) -> Bool {
        guard let opened else { return false }
        return opened.token == meta.changeToken && opened.size == Int64(meta.size)
            && opened.modifiedSeconds == meta.modifiedAt
    }

    private func plainTextOutcome(url: URL, policy: ContentSamplingPolicy, meta: FinderCore.FileMeta, run: RunState) -> FileOutcome {
        // Reads only the head and tail the sampling policy picks, or the whole file when small.
        // The size test uses the opened file: above the plain-text cap the planner asks for a
        // whole-file read, which FileReader refuses, so the file is indexed by name only.
        let (result, opened) = FileReader.readStamped(url, maxBytes: Int(policy.maxBytes)) { size in
            Int64(size) > policy.maxBytes ? nil : Self.sampleRanges(size: Int64(size), policy: policy)
        }
        if case .dataless = result { return .retryLater }
        if case .transientFailure = result {
            run.summary.readFailures += 1
            return .retryLater
        }
        guard matchesSnapshot(opened, meta) else { return .retryLater }
        switch result {
        case .chunks(let chunks):
            return sampledText(chunks, policy: policy).map(FileOutcome.content) ?? .nameOnly
        case .dataless:
            return .retryLater
        case .transientFailure:
            run.summary.readFailures += 1
            return .retryLater
        case .permanentFailure:
            return .nameOnly
        }
    }

    /// Writes one file's outcome. Runs under the lock. Returns true if the index changed.
    private func write(
        _ outcome: FileOutcome, meta: FinderCore.FileMeta, inLedger: Bool, changed: Bool, run: RunState
    ) -> Bool {
        let content: String?
        switch outcome {
        case .abandoned:
            return false
        case .retryLater:
            do {
                // Saved before the name-only entry can be committed.
                try retryLedger.add(meta.path)
            } catch {
                run.summary.ledgerFailures += 1
                NSLog("[Index] Could not save a retry for %@: %@", meta.name, error.localizedDescription)
                return false
            }
            // An unchanged file still waiting keeps whatever the index already has.
            guard changed else { return false }
            content = nil
        case .nameOnly:
            content = nil
        case .content(let text):
            content = text
        }

        let ok = inLedger
            ? FinderCore.addOrUpdateForced(meta: meta, content: content)
            : FinderCore.addOrUpdate(meta: meta, content: content)
        guard ok else {
            run.summary.writeFailures += 1
            return false
        }
        if inLedger, case .retryLater = outcome {
            return true
        }
        if inLedger { retryLedger.markResolved(meta.path) }
        return true
    }

    /// Commits pending writes; resolved retries are dropped only after a successful commit.
    /// Returns whether it committed (false also when `token` is no longer current).
    @discardableResult
    private func commit(token: Int, run: RunState) -> Bool {
        let committed = locked(token) { commitLocked(run: run) } ?? false
        run.lastCommit = Date()
        return committed
    }

    /// Commits under the lock. On failure, staged writes and resolutions are discarded together,
    /// so the files they covered are picked up again by the next pass. Returns whether it committed.
    @discardableResult
    private func commitLocked(run: RunState) -> Bool {
        guard FinderCore.commitAndRefresh() else {
            run.summary.commitFailures += 1
            abandonStagedWritesLocked()
            return false
        }
        do {
            try retryLedger.commitResolved()
        } catch {
            run.summary.ledgerFailures += 1
        }
        return true
    }

    // MARK: - Per root

    private func indexRoot(
        _ root: URL,
        run: RunState,
        policy: ContentSamplingPolicy,
        phase: IndexPhase,
        fullListing: Bool,
        token: Int
    ) async -> (outcome: IndexRunSummary.RootOutcome, quickPassDone: Bool) {
        NSLog("[Index] indexRoot starting for: %@", root.path)
        guard root.startAccessingSecurityScopedResource() else {
            NSLog("[Index] Failed to access security-scoped resource for: %@", root.path)
            return (.init(path: root.path, accessible: false, traversalComplete: false), false)
        }
        defer { root.stopAccessingSecurityScopedResource() }

        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isRegularFileKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .creationDateKey,
            .addedToDirectoryDateKey
        ]
        var traversalComplete = true
        // The quick pass did all it set out to do: every entry up to its cap was read and every
        // recent file was processed. Unlike `traversalComplete`, reaching the cap does not clear it.
        var quickScopeComplete = true
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .producesRelativePathURLs],
            errorHandler: { url, error in
                NSLog("[Index] Could not read %@: %@", url.path, error.localizedDescription)
                traversalComplete = false
                quickScopeComplete = false
                return true
            })
        else {
            NSLog("[Index] Failed to create enumerator for: %@", root.path)
            return (.init(path: root.path, accessible: true, traversalComplete: false), false)
        }

        var bucketed: [[PendingFile]] = Array(repeating: [], count: RecencyBucket.allCases.count)
        var seenPaths = Set<String>()
        let now = Date()
        var fileCount = 0

        // A quick pass over a folder already indexed looks at no more than 20,000 entries; a new
        // folder, an empty index and the background pass list everything.
        let enumerationLimit: Int? = fullListing ? nil : 20000

        // Names are written while listing, before any text is read, so every listed file can be
        // found by name within seconds. Only files the index lacks get a (text-pending) entry.
        let folderName = root.lastPathComponent
        var nameBatch: [FinderCore.FileMeta] = []
        /// Names staged since the last commit; they count as added only once committed.
        var stagedNames = 0
        var folderNamesAdded = 0
        func commitNames() {
            if commit(token: token, run: run) {
                run.namesAdded += stagedNames
                folderNamesAdded += stagedNames
            }
            stagedNames = 0
        }
        var listedCount = 0
        var lastListingStatus = Date.distantPast
        nameBatch.reserveCapacity(nameBatchSize)
        let thisListing = beginListing(token: token)
        /// Shows listing progress, at most once a second, even when every name is already known.
        func publishListingStatus(force: Bool = false) {
            let nowDate = Date()
            guard force || nowDate.timeIntervalSince(lastListingStatus) >= 1 else { return }
            lastListingStatus = nowDate
            let listed = listedCount
            let added = folderNamesAdded
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(token, ignoringTaskCancellation: true),
                      self.isCurrentListing(thisListing) else { return }
                self.status = listed == 0
                    ? "Listing files in \(folderName)…"
                    : "Listing files in \(folderName)… \(listed) checked, \(added) new"
            }
        }
        publishListingStatus(force: true)
        func flushNames() {
            guard !nameBatch.isEmpty else { return }
            let batch = nameBatch
            nameBatch.removeAll(keepingCapacity: true)
            let result: (added: Int, failed: Int)? = locked(token) {
                var added = 0
                var failed = 0
                for meta in batch {
                    switch FinderCore.addNameIfAbsent(meta: meta) {
                    case .some(true): added += 1
                    case .some(false): break
                    case .none: failed += 1
                    }
                }
                return (added, failed)
            }
            guard let result else {
                traversalComplete = false
                quickScopeComplete = false
                return
            }
            run.summary.writeFailures += result.failed
            listedCount += batch.count
            stagedNames += result.added
            if stagedNames > 0 && Date().timeIntervalSince(run.lastCommit) > 2.0 { commitNames() }
            publishListingStatus()
        }

        while let entry = enumerator.nextObject() as? URL {
            fileCount += 1
            if Task.isCancelled {
                traversalComplete = false
                quickScopeComplete = false
                break
            }
            if let limit = enumerationLimit, fileCount > limit {
                traversalComplete = false
                break
            }

            let values: URLResourceValues
            do {
                values = try entry.resourceValues(forKeys: keys)
            } catch {
                traversalComplete = false
                quickScopeComplete = false
                continue
            }
            guard values.isDirectory != true else { continue }

            let modificationDate = values.contentModificationDate ?? now
            let bucket = RecencyBucket.bucket(for: now.timeIntervalSince(modificationDate))
            seenPaths.insert(entry.path)
            let pending = PendingFile(
                url: entry,
                size: Int64(values.fileSize ?? 0),
                modificationDate: modificationDate,
                createdAt: values.creationDate.map { Int64($0.timeIntervalSince1970.rounded(.down)) },
                addedAt: values.addedToDirectoryDate.map { Int64($0.timeIntervalSince1970.rounded(.down)) }
            )
            bucketed[bucket.rawValue].append(pending)
            nameBatch.append(FinderCore.FileMeta(
                path: entry.path,
                name: entry.lastPathComponent,
                ext: entry.pathExtension.isEmpty ? nil : entry.pathExtension,
                modifiedAt: Int64(modificationDate.timeIntervalSince1970),
                size: UInt64(max(pending.size, 0)),
                inode: 0,
                dev: 0,
                createdAt: pending.createdAt,
                addedAt: pending.addedAt))
            if nameBatch.count >= nameBatchSize { flushNames() }
        }
        flushNames()
        if stagedNames > 0 { commitNames() }
        endListing(thisListing)  // Later progress updates from this listing are dropped.

        let bucketsToProcess: [RecencyBucket] = phase == .initial ? [.last3Months] : RecencyBucket.allCases

        for bucket in bucketsToProcess {
            if !isCurrent(token) {
                traversalComplete = false
                quickScopeComplete = false
                break
            }
            // Newest first; the quick pass reads only the newest few hundred.
            let sorted = bucketed[bucket.rawValue].sorted { $0.modificationDate > $1.modificationDate }
            let files = phase == .initial ? Array(sorted.prefix(quickContentLimit)) : sorted
            if files.isEmpty { continue }

            await MainActor.run {
                if self.isCurrent(token, ignoringTaskCancellation: true) { self.status = bucket.startStatus }
            }

            for pending in files {
                if !isCurrent(token) {
                    traversalComplete = false
                    quickScopeComplete = false
                    break
                }
                if await process(pending, run: run, policy: policy, token: token), run.processed % 50 == 0 {
                    let runningTotal = run.processed
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrent(token, ignoringTaskCancellation: true) else { return }
                        self.filesIndexed = runningTotal
                        self.status = phase == .initial
                            ? "Indexed \(runningTotal) recent files…"
                            : "Indexed \(runningTotal) files in background…"
                    }
                }
            }
            commit(token: token, run: run)
        }

        // Files that were indexed under this root but no longer exist (deleted, renamed, moved
        // out) are removed, only after a complete walk of the whole root.
        if phase == .background && traversalComplete && isCurrent(token) {
            removeVanishedFiles(under: root.path, seen: seenPaths, run: run, token: token)
        }

        NSLog("[Index] indexRoot completed for %@, processed %d files", root.path, run.processed)
        return (.init(path: root.path, accessible: true, traversalComplete: traversalComplete),
                phase == .initial && quickScopeComplete)
    }

    private func removeVanishedFiles(under root: String, seen: Set<String>, run: RunState, token: Int) {
        guard let found = vanishedCandidates(root: root, scope: root, seen: seen, limit: nil, run: run, token: token),
              let candidates = found.paths, !candidates.isEmpty else { return }
        _ = removeCandidates(candidates, indexed: found.indexed, root: root, run: run, token: token)
    }

    /// Paths at or below `scope` (inside saved folder `root`) that the index or a retry,
    /// quarantine or slow-parse record knows, that were not in `seen`, and that are gone, plus
    /// the index rows under `scope` by bytes. `paths` is nil when more than `limit` paths would
    /// need checking. Nil when `token` is stale or the index couldn't be listed (counted as a
    /// write failure).
    private func vanishedCandidates(
        root: String, scope: String, seen: Set<String>, limit: Int?, run: RunState, token: Int
    ) -> (paths: [(String, RemovalReason)]?, indexed: Set<[UInt8]>)? {
        // List under the lock, check the file system outside it (searches stay responsive).
        let listed: (indexed: [String]?, recorded: [String])? = locked(token) {
            let recorded = Set(quarantine.entries.keys).union(slowParses.entries.keys).union(retryLedger.paths)
            return (FinderCore.indexedPaths(under: scope), Array(recorded))
        }
        guard let listed else { return nil }
        guard let indexed = listed.indexed else {
            run.summary.writeFailures += 1
            return nil
        }
        let prefix = scope.hasSuffix("/") ? scope : scope + "/"
        // Not enumerated is only a candidate: a hidden subfolder added as its own folder, for
        // example, is skipped here but still exists. Quarantine and slow-parse records under this
        // scope are candidates too, even when their index rows are already gone.
        // Seen paths compare by bytes: Swift String equality would treat an NFC and an NFD
        // spelling of the same name as one path.
        let seenBytes = Set(seen.map { Array($0.utf8) })
        let prefixBytes = Array(prefix.utf8)
        var byBytes: [[UInt8]: String] = [:]
        for path in indexed + listed.recorded.filter({ Array($0.utf8).starts(with: prefixBytes) }) {
            byBytes[Array(path.utf8)] = path
        }
        let indexedBytes = Set(indexed.map { Array($0.utf8) })
        let unseen = byBytes.filter { !seenBytes.contains($0.key) }
        if let limit, unseen.count > limit { return (nil, indexedBytes) }
        var candidates: [(String, RemovalReason)] = []
        for (key, path) in unseen {
            if FileReader.isGone(path, under: root) {
                candidates.append((path, .gone))
            } else if indexedBytes.contains(key), Self.isDirectory(path) {
                // An indexed file whose path is now a folder (the walk lists no folders).
                candidates.append((path, .replacedByFolder))
            }
        }
        return (candidates, indexedBytes)
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Removes each candidate's index row (when `indexed` has one) and then its records,
    /// re-checking each reason right before it goes. Deletions are committed in the same locked
    /// section before any record is dropped. Returns the number of index rows removed, or nil
    /// when `token` is stale or the commit failed (everything is then left for the next sweep).
    private func removeCandidates(
        _ candidates: [(String, RemovalReason)], indexed: Set<[UInt8]>, root: String, run: RunState, token: Int
    ) -> Int? {
        let recorded: Set<String>? = locked(token) {
            Set(quarantine.entries.keys).union(slowParses.entries.keys).union(retryLedger.paths)
        }
        guard let recorded else { return nil }
        // Ledger, quarantine, slow-parse and placeholder records are keyed by Swift String, which
        // treats NFC and NFD spellings as one key. If a canonically equivalent spelling still
        // exists on disk (a normalization-only rename, possibly in another root), those records
        // belong to that live file and stay; they resolve when it is next processed. Only paths
        // with records need the check (a cloud placeholder always has a retry record). It runs
        // here, outside the lock, with one listing per directory for the whole sweep.
        var listings: [String: FileReader.DirectoryListing] = [:]
        func listing(_ directory: String) -> FileReader.DirectoryListing {
            if let cached = listings[directory] { return cached }
            let listing = FileReader.rawEntries(of: directory)
            listings[directory] = listing
            return listing
        }
        let liveEquivalent = Set(candidates.filter { recorded.contains($0.0) }.filter { candidate in
            switch candidate.1 {
            case .gone:
                return FileReader.hasEquivalentSpelling(candidate.0, under: root, listing: listing)
            case .replacedByFolder:
                // The folder itself has these exact bytes; only a different, equivalent spelling
                // beside it (a distinct live file) keeps the records.
                let name = Array((candidate.0 as NSString).lastPathComponent.utf8)
                let wanted = String(decoding: name, as: UTF8.self)
                guard case .entries(let entries) = listing((candidate.0 as NSString).deletingLastPathComponent)
                else { return true }
                return entries.contains { $0 != name && String(decoding: $0, as: UTF8.self) == wanted }
            }
        }.map { Array($0.0.utf8) })

        func stillApplies(_ path: String, _ reason: RemovalReason) -> Bool {
            switch reason {
            case .gone:
                // A path that came back (a sync client restoring it) keeps its entry and records.
                return FileReader.isGone(path, under: root)
            case .replacedByFolder:
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
            }
        }

        let removed: (count: Int, quarantine: [String], paths: [String])? = locked(token) {
            var count = 0
            var paths: [String] = []
            for (path, reason) in candidates.sorted(by: { $0.0 < $1.0 }) where stillApplies(path, reason) {
                // Only a path that had an index row counts as removed (and needs a commit).
                if indexed.contains(Array(path.utf8)) {
                    guard FinderCore.removePath(path) else {
                        run.summary.writeFailures += 1
                        continue
                    }
                    count += 1
                }
                // Only a path with a retry, quarantine or slow-parse record has records to drop (a
                // cloud placeholder always has a retry record).
                guard recorded.contains(path) else { continue }
                // Records that belong to a live equivalent spelling stay (see above).
                if liveEquivalent.contains(Array(path.utf8)) { continue }
                paths.append(path)
                // Records about a file that no longer exists are dropped with it, once committed.
                retryLedger.markResolved(path)
            }
            guard count > 0 || !paths.isEmpty else { return (0, quarantine.entries.keys.sorted(), []) }
            // A failed commit discards the deletions and resolutions; the records stay, and the
            // paths are candidates again on the next sweep.
            guard commitLocked(run: run) else { return nil }
            for path in paths {
                // A failure keeps the pass incomplete; the record stays a candidate next sweep.
                if quarantine.entries[path] != nil, (try? quarantine.remove(path: path)) == nil {
                    run.summary.ledgerFailures += 1
                }
                if slowParses.entries[path] != nil, (try? slowParses.remove(path: path)) == nil {
                    run.summary.ledgerFailures += 1
                }
            }
            return (count, quarantine.entries.keys.sorted(), paths)
        } ?? nil
        run.lastCommit = Date()
        guard let removed else { return nil }
        guard removed.count > 0 || !removed.paths.isEmpty else { return 0 }
        NSLog("[Index] Removed %d vanished paths under %@", removed.count, root)
        Task { @MainActor [weak self] in
            guard let self, self.isCurrent(token, ignoringTaskCancellation: true) else { return }
            self.quarantinedPaths = removed.quarantine
            for path in removed.paths { self.cloudPlaceholders.remove(path) }
        }
        return removed.count
    }

    // MARK: - Plain text

    /// The head and tail byte ranges to read for a file of `size`, or nil to read it whole.
    static func sampleRanges(size: Int64, policy: ContentSamplingPolicy) -> [Range<Int>]? {
        guard size > 0 else { return nil }
        let sampleBudget = min(Int64(Double(size) * policy.coverageFraction), min(policy.maxBytes, size))
        if !policy.isEnabled || size <= policy.smallFileThreshold || sampleBudget <= 0 || sampleBudget >= size {
            return nil
        }
        var headBytes = min(Int64(Double(size) * policy.headFraction), sampleBudget)
        var tailBytes = max(sampleBudget - headBytes, 0)
        if headBytes < policy.minHeadBytes && sampleBudget >= policy.minHeadBytes {
            headBytes = min(policy.minHeadBytes, sampleBudget)
            tailBytes = max(sampleBudget - headBytes, 0)
        }
        if tailBytes < policy.minTailBytes && (sampleBudget - headBytes) >= policy.minTailBytes {
            tailBytes = min(policy.minTailBytes, sampleBudget - headBytes)
            headBytes = max(sampleBudget - tailBytes, 0)
        }
        headBytes = min(headBytes, size)
        tailBytes = min(tailBytes, max(0, sampleBudget - headBytes))
        if headBytes + tailBytes >= size { return nil }
        var ranges = [0..<Int(headBytes)]
        if tailBytes > 0 { ranges.append(Int(size - tailBytes)..<Int(size)) }
        return ranges
    }

    /// Decodes a whole file (one chunk) or its sampled head and tail. Returns nil for binary data.
    private func sampledText(_ chunks: [[UInt8]], policy: ContentSamplingPolicy) -> String? {
        guard let head = chunks.first, !head.isEmpty else { return nil }
        if chunks.count == 1 {
            return isLikelyBinary(head[...]) ? nil : decode(head[...])
        }
        if isLikelyBinary(head[...], sniffLimit: policy.sniffBytes) { return nil }
        let tail = chunks[1]
        if tail.isEmpty || isLikelyBinary(tail[...], sniffLimit: policy.sniffBytes) { return decode(head[...]) }
        let headString = decode(head[...])
        let tailString = decode(tail[...])
        if tailString.isEmpty { return headString }
        if headString.isEmpty { return tailString }
        return headString + "\n…\n" + tailString
    }

    private func decode(_ bytes: ArraySlice<UInt8>) -> String {
        guard !bytes.isEmpty else { return "" }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func isLikelyBinary(_ data: ArraySlice<UInt8>, sniffLimit: Int = 8_192) -> Bool {
        guard !data.isEmpty else { return false }
        let sample = data.prefix(sniffLimit)
        if sample.contains(0) { return true }
        let nonPrintable = sample.reduce(0) { partial, byte -> Int in
            (byte < 9 || (byte > 13 && byte < 32)) ? partial + 1 : partial
        }
        return Double(nonPrintable) / Double(sample.count) > 0.10
    }
}

extension IndexCoordinator: @unchecked Sendable {}
