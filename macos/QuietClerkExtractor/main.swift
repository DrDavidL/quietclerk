import DocumentText
import Foundation

/// Parses one document at a time. A watchdog on its own queue ends the process if a parse runs
/// past `ExtractionTimeouts.helperWatchdog`, so a stuck PDFKit call cannot outlive it; the app
/// sees the interruption and quarantines only that document.
final class ExtractionService: NSObject, ExtractionServiceProtocol, @unchecked Sendable {
    static let shared = ExtractionService()

    private let parseQueue = DispatchQueue(label: "app.quietclerk.extractor.parse")
    private let watchdogQueue = DispatchQueue(label: "app.quietclerk.extractor.watchdog")
    private let lock = NSLock()
    private var busy = false

    func parse(_ bytes: Data, kind: String, requestID: Int, reply: @escaping @Sendable (Int, String?) -> Void) {
        lock.lock()
        if busy {
            lock.unlock()
            reply(ExtractionStatus.busy.rawValue, nil)
            return
        }
        busy = true
        lock.unlock()

        guard let documentKind = DocumentText.Kind(rawValue: kind) else {
            finish(reply, .noText, nil)
            return
        }
        // Tell the app this document is now ours, before any parsing work. Messages on one
        // connection arrive in order, so this precedes the reply.
        (NSXPCConnection.current()?.remoteObjectProxy as? ExtractionHostProtocol)?.parseStarted(requestID)
        parseQueue.async {
            // `finished` is only touched on `watchdogQueue`, so once the parse is marked finished
            // there, a timer that already fired cannot end the process under the next request.
            let watchdog = DispatchSource.makeTimerSource(queue: self.watchdogQueue)
            let parse = ParseFlag()
            watchdog.schedule(deadline: .now() + ExtractionTimeouts.helperWatchdog)
            watchdog.setEventHandler { if !parse.finished { _exit(0) } }
            watchdog.resume()

            let result = DocumentText.parse(bytes: [UInt8](bytes), kind: documentKind)
            self.watchdogQueue.sync {
                parse.finished = true
                watchdog.cancel()
            }

            switch result {
            case .text(let text): self.finish(reply, .ok, text)
            case .noText: self.finish(reply, .noText, nil)
            case .timedOut: self.finish(reply, .timedOut, nil)
            }
        }
    }

    private func finish(
        _ reply: @Sendable (Int, String?) -> Void, _ status: ExtractionStatus, _ text: String?
    ) {
        lock.lock()
        busy = false
        lock.unlock()
        reply(status.rawValue, text)
    }
}

/// Whether a parse has finished; read and written only on the watchdog queue.
final class ParseFlag: @unchecked Sendable {
    var finished = false
}

final class ServiceDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: ExtractionServiceProtocol.self)
        connection.exportedObject = ExtractionService.shared
        connection.remoteObjectInterface = NSXPCInterface(with: ExtractionHostProtocol.self)
        connection.resume()
        return true
    }
}

let delegate = ServiceDelegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
