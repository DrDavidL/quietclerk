import DocumentText
import Foundation

/// Sends document bytes to the QuietClerkExtractor helper, one request at a time.
///
/// The helper parses with no file or network access and exits on its own if a parse runs past its
/// watchdog, so a crashing, hanging or memory-hungry document can only take down the helper.
/// Every state that waits on the helper has a deadline measured from when the request was sent;
/// if the helper cannot be confirmed gone, it is treated as unavailable for the rest of the session.
final class ExtractionClient: @unchecked Sendable {
    enum Outcome: Equatable, Sendable {
        case text(String)
        case noText
        /// The helper crashed, hung or was killed on this document: quarantine it.
        case failed
        /// The helper could not take the document (unavailable or busy): retry it on a later pass.
        case unavailable
        /// The caller cancelled; record nothing.
        case cancelled
    }

    private enum State {
        case idle
        case busy
        /// Waiting for an abandoned or timed-out request to settle before sending another.
        case draining
        case unhealthy
    }

    /// Touched only on `queue`.
    private final class Request: @unchecked Sendable {
        let id: Int
        let connectionID: Int
        let sentAt = Date()
        var continuation: CheckedContinuation<Outcome, Never>?
        var settled = false
        var busyRetries = 0

        init(id: Int, connectionID: Int) {
            self.id = id
            self.connectionID = connectionID
        }
    }

    private let queue = DispatchQueue(label: "app.quietclerk.extraction-client")
    private let serviceName: String
    private var state: State = .idle
    private var connection: NSXPCConnection?
    private var connectionID = 0
    private var nextRequestID = 0
    private var current: Request?
    private var waiters: [(id: Int, continuation: CheckedContinuation<Bool, Never>)] = []
    private var nextWaiterID = 0

    private static let maxBusyRetries = 30

    init(serviceName: String = "app.quietclerk.mac.Extractor") {
        self.serviceName = serviceName
    }

    /// True once the helper could not be confirmed gone after a timeout; no more documents are
    /// sent this session.
    var isUnhealthy: Bool { queue.sync { state == .unhealthy } }

    func parse(_ bytes: [UInt8], kind: DocumentText.Kind) async -> Outcome {
        guard await acquireSlot() else {
            return Task.isCancelled ? .cancelled : .unavailable
        }
        let data = Data(bytes)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
                queue.async { self.send(data, kind: kind, continuation: continuation) }
            }
        } onCancel: {
            queue.async { self.callerCancelled() }
        }
    }

    // MARK: - Slot

    /// Waits until no request is in flight. Returns false when the helper is unhealthy or the
    /// caller was cancelled while waiting.
    private func acquireSlot() async -> Bool {
        let waiterID: Int = queue.sync {
            nextWaiterID += 1
            return nextWaiterID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                queue.async {
                    switch self.state {
                    case .idle:
                        self.state = .busy
                        continuation.resume(returning: true)
                    case .unhealthy:
                        continuation.resume(returning: false)
                    case .busy, .draining:
                        self.waiters.append((waiterID, continuation))
                    }
                }
            }
        } onCancel: {
            queue.async {
                if let index = self.waiters.firstIndex(where: { $0.id == waiterID }) {
                    self.waiters.remove(at: index).continuation.resume(returning: false)
                }
            }
        }
    }

    /// Moves to idle and hands the slot to the next waiter. Runs on `queue`.
    private func releaseSlot() {
        current = nil
        if state == .unhealthy {
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.continuation.resume(returning: false) }
            return
        }
        if waiters.isEmpty {
            state = .idle
        } else {
            state = .busy
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    // MARK: - Sending

    private func send(_ data: Data, kind: DocumentText.Kind, continuation: CheckedContinuation<Outcome, Never>) {
        let connection = currentConnection()
        nextRequestID += 1
        let request = Request(id: nextRequestID, connectionID: connectionID)
        request.continuation = continuation
        current = request
        dispatch(data, kind: kind, request: request, over: connection)

        // Runs even if the caller already cancelled, so a request the helper never answers still
        // reaches the drain deadline instead of holding the slot forever.
        queue.asyncAfter(deadline: .now() + ExtractionTimeouts.hostReply) { [weak self, weak request] in
            guard let self, let request, self.current === request else { return }
            self.timedOut(request)
        }
    }

    private func dispatch(_ data: Data, kind: DocumentText.Kind, request: Request, over connection: NSXPCConnection) {
        let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] error in
            self?.queue.async { self?.proxyFailed(request, error: error as NSError) }
        } as? ExtractionServiceProtocol
        guard let proxy else {
            queue.async { self.settle(request, .unavailable) }
            return
        }
        proxy.parse(data, kind: kind.rawValue) { [weak self] status, text in
            self?.queue.async { self?.replied(request, status: status, text: text, data: data, kind: kind) }
        }
    }

    private func currentConnection() -> NSXPCConnection {
        if let connection { return connection }
        connectionID += 1
        let id = connectionID
        let connection = NSXPCConnection(serviceName: serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: ExtractionServiceProtocol.self)
        connection.interruptionHandler = { [weak self] in
            self?.queue.async { self?.connectionLost(id, interrupted: true) }
        }
        connection.invalidationHandler = { [weak self] in
            self?.queue.async { self?.connectionLost(id, interrupted: false) }
        }
        connection.resume()
        self.connection = connection
        return connection
    }

    /// Drops the current connection without waiting for its callbacks; late callbacks carry an
    /// old connection ID and are ignored.
    private func discardConnection() {
        guard let connection else { return }
        connection.interruptionHandler = nil
        connection.invalidationHandler = nil
        connection.invalidate()
        self.connection = nil
    }

    // MARK: - Events (all on `queue`)

    private func replied(_ request: Request, status: Int, text: String?, data: Data, kind: DocumentText.Kind) {
        guard current === request, request.connectionID == connectionID else { return }
        switch ExtractionStatus(rawValue: status) {
        case .ok:
            finish(request, text.map(Outcome.text) ?? .noText)
        case .noText:
            finish(request, .noText)
        case .busy:
            // Another parse is still running in the helper (an earlier request that was
            // abandoned). Try again shortly, within this request's deadline.
            guard state == .busy, request.busyRetries < Self.maxBusyRetries else {
                finish(request, .unavailable)
                return
            }
            request.busyRetries += 1
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.current === request, let connection = self.connection else { return }
                self.dispatch(data, kind: kind, request: request, over: connection)
            }
        case nil:
            finish(request, .unavailable)
        }
    }

    private func proxyFailed(_ request: Request, error: NSError) {
        guard current === request, request.connectionID == connectionID else { return }
        connectionLost(connectionID, interrupted: error.code == NSXPCConnectionInterrupted)
    }

    /// The helper process died (interrupted) or the connection can no longer be used (invalidated).
    private func connectionLost(_ id: Int, interrupted: Bool) {
        guard id == connectionID else { return }
        discardConnection()
        guard let request = current else { return }
        if interrupted || Date().timeIntervalSince(request.sentAt) >= ExtractionTimeouts.helperWatchdog {
            // The helper died while this document was being parsed.
            finish(request, .failed)
        } else {
            finish(request, .unavailable)
        }
    }

    private func timedOut(_ request: Request) {
        // The helper's own watchdog should already have ended it. Quarantine the document (unless
        // the caller cancelled), then wait a bounded time for the helper to be confirmed gone
        // before sending anything else.
        settle(request, .failed)
        state = .draining
        queue.asyncAfter(deadline: .now() + ExtractionTimeouts.drain) { [weak self, weak request] in
            guard let self, let request, self.current === request, self.state == .draining else { return }
            self.discardConnection()
            self.state = .unhealthy
            self.releaseSlot()
        }
    }

    private func callerCancelled() {
        guard let request = current, !request.settled else { return }
        // Answer the caller now, but keep the slot until the helper replies, dies, or the
        // request's deadline passes, so nothing is sent into a helper that is still parsing.
        settle(request, .cancelled)
        state = .draining
    }

    /// Resolves the caller (once) and frees the slot.
    private func finish(_ request: Request, _ outcome: Outcome) {
        settle(request, outcome)
        if current === request {
            if state != .unhealthy { state = .busy }
            releaseSlot()
        }
    }

    /// Resolves the caller once without freeing the slot.
    private func settle(_ request: Request, _ outcome: Outcome) {
        guard !request.settled else { return }
        request.settled = true
        request.continuation?.resume(returning: outcome)
        request.continuation = nil
    }
}
