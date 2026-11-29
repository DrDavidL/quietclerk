import DocumentText
import Foundation

/// Sends document bytes to the QuietClerkExtractor helper, one request at a time.
///
/// The helper parses with no file or network access and exits on its own if a parse runs past its
/// watchdog, so a crashing, hanging or memory-hungry document can only take down the helper.
/// Every state that waits on the helper has a deadline measured from when the request was sent;
/// if the helper cannot be confirmed gone, it is treated as unavailable for the rest of the session.
///
/// Each call has its own identity from the moment it is made, so a cancellation only ever
/// affects the call that was cancelled. All state lives on `queue`.
final class ExtractionClient: @unchecked Sendable {
    enum Outcome: Equatable, Sendable {
        case text(String)
        case noText
        /// The helper crashed, hung or was killed while parsing this document: quarantine it.
        case failed
        /// The helper could not take the document (unavailable or busy): retry it on a later pass.
        case unavailable
        /// The document's time budget ran out before any text: retry, a bounded number of times.
        case timedOut
        /// The caller cancelled; record nothing.
        case cancelled
    }

    private enum State {
        case idle
        /// A request is in flight.
        case busy
        /// Waiting for an abandoned or timed-out request to settle before sending another.
        case draining
        case unhealthy
    }

    /// One call to `parse`, from registration to its outcome.
    private final class Caller: @unchecked Sendable {
        let id: Int
        let data: Data
        let kind: DocumentText.Kind
        var continuation: CheckedContinuation<Outcome, Never>?

        init(id: Int, data: Data, kind: DocumentText.Kind, continuation: CheckedContinuation<Outcome, Never>) {
            self.id = id
            self.data = data
            self.kind = kind
            self.continuation = continuation
        }

        /// Resolves the caller once.
        func resolve(_ outcome: Outcome) {
            continuation?.resume(returning: outcome)
            continuation = nil
        }
    }

    /// The request occupying the helper slot.
    private final class Request: @unchecked Sendable {
        let caller: Caller
        let connectionID: Int
        /// Identifies one send; changes on every busy retry.
        var attemptID = 0
        /// True while a parse message is outstanding (not during a busy back-off).
        var attemptInFlight = false
        /// True once the helper reported starting to parse this attempt. Only an admitted
        /// document can be quarantined.
        var admitted = false
        var busyRetries = 0

        init(caller: Caller, connectionID: Int) {
            self.caller = caller
            self.connectionID = connectionID
        }
    }

    private let queue = DispatchQueue(label: "app.quietclerk.extraction-client")

    fileprivate func queueAsync(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }
    private let serviceName: String
    private var state: State = .idle
    private var connection: NSXPCConnection?
    private var connectionID = 0
    private var current: Request?
    private var waiting: [Caller] = []
    /// Cancellations that arrived before their call was registered.
    private var cancelledEarly: Set<Int> = []
    private var nextCallerID = 0
    private var nextAttemptID = 0

    private static let maxBusyRetries = 30

    init(serviceName: String = "app.quietclerk.mac.Extractor") {
        self.serviceName = serviceName
    }

    /// True once the helper could not be confirmed gone after a timeout; no more documents are
    /// sent this session.
    var isUnhealthy: Bool { queue.sync { state == .unhealthy } }

    func parse(_ bytes: [UInt8], kind: DocumentText.Kind) async -> Outcome {
        let id: Int = queue.sync {
            nextCallerID += 1
            return nextCallerID
        }
        let data = Data(bytes)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
                queue.async {
                    self.register(Caller(id: id, data: data, kind: kind, continuation: continuation))
                }
            }
        } onCancel: {
            queue.async { self.cancel(callerID: id) }
        }
    }

    // MARK: - Callers (all on `queue`)

    private func register(_ caller: Caller) {
        if cancelledEarly.remove(caller.id) != nil {
            caller.resolve(.cancelled)
            return
        }
        switch state {
        case .unhealthy:
            caller.resolve(.unavailable)
        case .idle:
            start(caller)
        case .busy, .draining:
            waiting.append(caller)
        }
    }

    private func cancel(callerID id: Int) {
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index).resolve(.cancelled)
        } else if let request = current, request.caller.id == id {
            guard request.attemptInFlight else {
                // Backing off from `busy`: nothing is in the helper, so free the slot now.
                finish(request, .cancelled)
                return
            }
            // Answer the caller now, but keep the slot until the helper replies, dies, or the
            // request's deadline passes, so nothing is sent into a helper that may still be parsing.
            request.caller.resolve(.cancelled)
            state = .draining
        } else {
            // Not registered yet: `register` will see this. (If the call already finished, the
            // entry is never consulted.)
            cancelledEarly.insert(id)
        }
    }

    /// Frees the slot and starts the next waiting caller, if any.
    private func releaseSlot() {
        current = nil
        if state == .unhealthy {
            let pending = waiting
            waiting.removeAll()
            pending.forEach { $0.resolve(.unavailable) }
            return
        }
        state = .idle
        if !waiting.isEmpty {
            start(waiting.removeFirst())
        }
    }

    // MARK: - Sending

    private func start(_ caller: Caller) {
        state = .busy
        let connection = currentConnection()
        let request = Request(caller: caller, connectionID: connectionID)
        current = request
        dispatch(request, over: connection)
    }

    private func dispatch(_ request: Request, over connection: NSXPCConnection) {
        let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] error in
            self?.queue.async { self?.proxyFailed(request, error: error as NSError) }
        } as? ExtractionServiceProtocol
        guard let proxy else {
            finish(request, .unavailable)
            return
        }
        nextAttemptID += 1
        let attempt = nextAttemptID
        request.attemptID = attempt
        request.attemptInFlight = true
        request.admitted = false
        proxy.parse(request.caller.data, kind: request.caller.kind.rawValue, requestID: attempt) { [weak self] status, text in
            self?.queue.async { self?.replied(request, attempt: attempt, status: status, text: text) }
        }
        // The helper answers or admits almost at once; silence means the connection is wedged.
        // Runs even if the caller already cancelled, so the slot is never held forever.
        queue.asyncAfter(deadline: .now() + ExtractionTimeouts.admission) { [weak self, weak request] in
            guard let self, let request, self.current === request, request.attemptID == attempt,
                request.attemptInFlight, !request.admitted
            else { return }
            self.discardConnection()
            self.finish(request, .unavailable)
        }
    }

    /// The helper reported starting to parse `attempt`; from now the parse deadline runs.
    fileprivate func parseStarted(_ attempt: Int, connectionID id: Int) {
        guard id == connectionID, let request = current, request.attemptID == attempt,
            request.attemptInFlight, !request.admitted
        else { return }
        request.admitted = true
        queue.asyncAfter(deadline: .now() + ExtractionTimeouts.hostReply) { [weak self, weak request] in
            guard let self, let request, self.current === request, request.attemptID == attempt else { return }
            self.timedOut(request)
        }
    }

    private func currentConnection() -> NSXPCConnection {
        if let connection { return connection }
        connectionID += 1
        let id = connectionID
        let connection = NSXPCConnection(serviceName: serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: ExtractionServiceProtocol.self)
        connection.exportedInterface = NSXPCInterface(with: ExtractionHostProtocol.self)
        connection.exportedObject = HostReceiver(client: self, connectionID: id)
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

    private func replied(_ request: Request, attempt: Int, status: Int, text: String?) {
        guard current === request, request.connectionID == connectionID, request.attemptID == attempt,
            request.attemptInFlight
        else { return }
        request.attemptInFlight = false
        request.admitted = false
        switch ExtractionStatus(rawValue: status) {
        case .ok:
            finish(request, text.map(Outcome.text) ?? .noText)
        case .noText:
            finish(request, .noText)
        case .timedOut:
            finish(request, .timedOut)
        case .busy:
            // An earlier, abandoned parse is still running in the helper. Back off and try again
            // within this request's deadline; the helper is not parsing this document meanwhile.
            guard state == .busy, request.busyRetries < Self.maxBusyRetries else {
                finish(request, .unavailable)
                return
            }
            request.busyRetries += 1
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.current === request, self.state == .busy else { return }
                guard let connection = self.connection, request.connectionID == self.connectionID else {
                    self.finish(request, .unavailable)
                    return
                }
                self.dispatch(request, over: connection)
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
        // Quarantine only a document the helper had started parsing when its process died.
        let wasParsing = interrupted && request.attemptInFlight && request.admitted
        finish(request, wasParsing ? .failed : .unavailable)
    }

    private func timedOut(_ request: Request) {
        guard request.attemptInFlight, request.admitted else {
            // Nothing of ours is being parsed in the helper.
            finish(request, .unavailable)
            return
        }
        // The helper's own watchdog should already have ended it. Quarantine the document, then
        // wait a bounded time for the helper to be confirmed gone before sending anything else.
        request.caller.resolve(.failed)
        state = .draining
        queue.asyncAfter(deadline: .now() + ExtractionTimeouts.drain) { [weak self, weak request] in
            guard let self, let request, self.current === request, self.state == .draining else { return }
            self.discardConnection()
            self.state = .unhealthy
            self.releaseSlot()
        }
    }

    /// Resolves the caller (if still waiting) and frees the slot.
    private func finish(_ request: Request, _ outcome: Outcome) {
        request.attemptInFlight = false
        request.admitted = false
        request.caller.resolve(outcome)
        if current === request {
            releaseSlot()
        }
    }
}

/// Receives `parseStarted` from the helper and hands it to the client's queue.
private final class HostReceiver: NSObject, ExtractionHostProtocol, @unchecked Sendable {
    private weak var client: ExtractionClient?
    private let connectionID: Int

    init(client: ExtractionClient, connectionID: Int) {
        self.client = client
        self.connectionID = connectionID
    }

    func parseStarted(_ requestID: Int) {
        guard let client else { return }
        let id = connectionID
        client.queueAsync { client.parseStarted(requestID, connectionID: id) }
    }
}
