import Foundation

/// The XPC interface of the QuietClerkExtractor helper. The app reads a document's bytes and sends
/// them here; the helper, which has no file or network access, parses them and replies.
@objc public protocol ExtractionServiceProtocol {
    /// Replies with an `ExtractionStatus` raw value and, for `.ok`, the extracted text. Before it
    /// starts parsing, the helper calls `ExtractionHostProtocol.parseStarted(requestID)` on the
    /// same connection, so the app knows the document was actually admitted.
    func parse(_ bytes: Data, kind: String, requestID: Int, reply: @escaping @Sendable (Int, String?) -> Void)
}

/// Exported by the app on the helper connection.
@objc public protocol ExtractionHostProtocol {
    /// The helper accepted request `requestID` and is about to parse it.
    func parseStarted(_ requestID: Int)
}

public enum ExtractionStatus: Int, Sendable {
    case ok = 0
    case noText = 1
    /// Another parse is running; nothing was queued.
    case busy = 2
    /// The PDF time budget ran out before any usable text.
    case timedOut = 3
}

public enum ExtractionTimeouts {
    /// The helper exits on its own if one parse runs longer than this.
    public static let helperWatchdog: TimeInterval = 30
    /// The app gives up waiting for a reply after this, counted from when the helper reported
    /// starting the parse.
    public static let hostReply: TimeInterval = 35
    /// The helper should admit or refuse a request almost at once; without an answer by then the
    /// request is retried later and the connection is replaced.
    public static let admission: TimeInterval = 15
    /// After giving up, the app waits this long for the helper to exit before treating it as
    /// unavailable for the rest of the session.
    public static let drain: TimeInterval = 15
}
