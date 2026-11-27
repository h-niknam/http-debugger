import Foundation

/// A request as seen by the proxy, ready to show in the traffic list.
public struct CapturedRequest: Sendable {
    public let id: UUID
    public let startedAt: Date
    public let clientAddress: String
    public let method: String
    public let url: URL
    public let headers: [HeaderField]
    public let body: Data

    public init(id: UUID, startedAt: Date, clientAddress: String, method: String, url: URL, headers: [HeaderField], body: Data) {
        self.id = id
        self.startedAt = startedAt
        self.clientAddress = clientAddress
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

public struct CapturedResponse: Sendable {
    public let statusCode: Int
    public let headers: [HeaderField]
    /// Body for display. Gzip bodies are already decompressed.
    public let body: Data
    public let bodyTruncated: Bool
    public let finishedAt: Date

    public init(statusCode: Int, headers: [HeaderField], body: Data, bodyTruncated: Bool, finishedAt: Date) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.bodyTruncated = bodyTruncated
        self.finishedAt = finishedAt
    }
}

/// A request or response held at a breakpoint, waiting for the user.
public struct BreakpointPause: Identifiable, Sendable {
    public enum Stage: String, Sendable { case request, response }

    public let id: UUID
    public let transactionID: UUID
    public let ruleID: UUID
    public let ruleName: String
    public let stage: Stage
    public var method: String
    public var url: String
    public var statusCode: Int
    public var headers: [HeaderField]
    public var body: Data

    public init(id: UUID = UUID(), transactionID: UUID, ruleID: UUID, ruleName: String, stage: Stage,
                method: String, url: String, statusCode: Int, headers: [HeaderField], body: Data) {
        self.id = id
        self.transactionID = transactionID
        self.ruleID = ruleID
        self.ruleName = ruleName
        self.stage = stage
        self.method = method
        self.url = url
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

public enum BreakpointDecision: Sendable {
    /// Continue with these (possibly edited) values.
    case proceed(BreakpointPause)
    /// Fail the request: the app sees a network error.
    case abort
}

/// One WebSocket message seen on a decrypted connection.
public struct WebSocketMessage: Identifiable, Sendable {
    public enum Direction: String, Sendable { case sent, received }
    public enum Kind: String, Sendable { case text, binary, close }

    public let id: UUID
    public let direction: Direction
    public let kind: Kind
    /// The first 256 KB of the message.
    public let payload: Data
    public let size: Int
    public let at: Date

    public init(id: UUID = UUID(), direction: Direction, kind: Kind, payload: Data, size: Int, at: Date) {
        self.id = id
        self.direction = direction
        self.kind = kind
        self.payload = payload
        self.size = size
        self.at = at
    }
}

/// Why an HTTPS connection was passed through without decrypting it.
public enum TunnelReason: String, Sendable {
    /// The host is on the bypass list (system services, for example).
    case bypassList
    /// The user chose to decrypt only some hosts, and this isn't one of them.
    case notInDecryptList
    /// The app on the device rejected our certificate recently.
    case certificateNotTrusted
}

/// Everything the proxy reports to the app.
public enum ProxyEvent: Sendable {
    case requestStarted(CapturedRequest)
    case requestFinished(id: UUID, response: CapturedResponse)
    case requestFailed(id: UUID, message: String, finishedAt: Date)
    /// Rules changed this request (Map Local, Map Remote, Rewrite, Breakpoint, Block).
    case rulesApplied(id: UUID, rules: [AppliedRule])
    /// A request or response is paused; answer with `ProxyServer.resume(_:with:)`.
    case breakpointHit(BreakpointPause)
    case webSocketMessage(id: UUID, message: WebSocketMessage)
    case tunnelOpened(id: UUID, host: String, port: Int, clientAddress: String, reason: TunnelReason, at: Date)
    /// A TLS handshake with our certificate succeeded: the client trusts us.
    case certificateTrusted(host: String, clientAddress: String)
    /// A client refused our certificate (or closed during the handshake).
    case certificateRejected(host: String, clientAddress: String)
    case setupPageVisited(clientAddress: String, userAgent: String)
    /// `forApple` is true for the iPhone/iPad profile.
    case certificateDownloaded(clientAddress: String, forApple: Bool)
    /// A device on the local network tried to use the proxy and needs approval.
    case deviceNeedsApproval(clientAddress: String)
}
