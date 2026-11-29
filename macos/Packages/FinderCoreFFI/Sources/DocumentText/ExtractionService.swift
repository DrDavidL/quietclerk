import Foundation

/// The XPC interface of the QuietClerkExtractor helper. The app reads a document's bytes and sends
/// them here; the helper, which has no file or network access, parses them and replies.
@objc public protocol ExtractionServiceProtocol {
    /// Replies with an `ExtractionStatus` raw value and, for `.ok`, the extracted text.
    func parse(_ bytes: Data, kind: String, reply: @escaping @Sendable (Int, String?) -> Void)
}

public enum ExtractionStatus: Int, Sendable {
    case ok = 0
    case noText = 1
    /// Another parse is running; nothing was queued.
    case busy = 2
}

public enum ExtractionTimeouts {
    /// The helper exits on its own if one parse runs longer than this.
    public static let helperWatchdog: TimeInterval = 30
    /// The app gives up waiting for a reply after this, counted from sending the request.
    public static let hostReply: TimeInterval = 35
    /// After giving up, the app waits this long for the helper to exit before treating it as
    /// unavailable for the rest of the session.
    public static let drain: TimeInterval = 15
}
