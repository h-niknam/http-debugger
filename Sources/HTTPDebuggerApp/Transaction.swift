import Foundation
import HTTPDebuggerCore

/// One row in the traffic list.
struct Transaction: Identifiable {
    enum State: Equatable {
        case pending
        case completed
        case failed(String)
        case tunnel(TunnelReason)
    }

    let id: UUID
    let startedAt: Date
    let method: String
    let url: URL
    let clientAddress: String
    var requestHeaders: [HeaderField]
    var requestBody: Data
    var statusCode: Int?
    var responseHeaders: [HeaderField] = []
    var responseBody = Data()
    var bodyTruncated = false
    var appliedRules: [AppliedRule] = []
    var webSocketMessages: [WebSocketMessage] = []
    var finishedAt: Date?
    var state: State = .pending

    static let maxWebSocketMessages = 2000

    /// The Map Local rule that answered this request, if any.
    var mappedRuleID: UUID? { appliedRules.first { $0.kind == .mapLocal }?.ruleID }

    /// Rule kinds that touched this request, once each, in order.
    var appliedKinds: [RuleKind] {
        var seen: [RuleKind] = []
        for rule in appliedRules where !seen.contains(rule.kind) { seen.append(rule.kind) }
        return seen
    }

    var isWebSocket: Bool { statusCode == 101 || !webSocketMessages.isEmpty }

    var host: String { url.host ?? "" }

    var pathAndQuery: String {
        if isTunnel { return "" }
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty { path += "?" + query }
        return path
    }

    var isTunnel: Bool {
        if case .tunnel = state { return true }
        return false
    }

    var isMapped: Bool { mappedRuleID != nil }
    var isChangedByRules: Bool { !appliedRules.isEmpty }

    var statusText: String {
        switch state {
        case .pending: return "…"
        case .completed: return statusCode.map(String.init) ?? "—"
        case .failed: return "Failed"
        case .tunnel: return "Tunnel"
        }
    }

    var durationText: String {
        guard let finishedAt else { return "" }
        let ms = finishedAt.timeIntervalSince(startedAt) * 1000
        if ms < 1000 { return "\(Int(ms.rounded())) ms" }
        return String(format: "%.1f s", ms / 1000)
    }

    var responseContentType: String? {
        responseHeaders.first { $0.name.lowercased() == "content-type" }?.value
    }

    /// Text used by the URL filter at the bottom of the list.
    var filterText: String {
        let kinds = appliedKinds.map(\.badge).joined(separator: " ")
        return "\(method) \(url.absoluteString) \(statusCode.map(String.init) ?? "") \(kinds) \(isWebSocket ? "ws websocket" : "")".lowercased()
    }

    /// The search in the toolbar: looks at everything, request and response alike.
    func matches(_ search: TextSearch) -> Bool {
        if search.matches(url.absoluteString) || search.matches(method) { return true }
        if let statusCode, search.matches(String(statusCode)) { return true }
        if case .failed(let message) = state, search.matches(message) { return true }
        for header in requestHeaders + responseHeaders where search.matches("\(header.name): \(header.value)") { return true }
        if search.matches(requestBody) || search.matches(responseBody) { return true }
        return webSocketMessages.contains { search.matches($0.payload) }
    }

    func curlCommand() -> String {
        var parts = ["curl", "-X", method, Shell.quote(url.absoluteString)]
        for header in requestHeaders where !["host", "content-length", "accept-encoding", "proxy-connection", "connection"].contains(header.name.lowercased()) {
            parts += ["-H", Shell.quote("\(header.name): \(header.value)")]
        }
        if !requestBody.isEmpty, let text = String(data: requestBody, encoding: .utf8) {
            parts += ["--data-raw", Shell.quote(text)]
        }
        return parts.joined(separator: " ")
    }
}

extension Transaction {
    // MARK: HAR

    init(har entry: HAREntry) {
        self.init(id: UUID(), startedAt: entry.startedAt, method: entry.method, url: entry.url, clientAddress: "Imported",
                  requestHeaders: entry.requestHeaders, requestBody: entry.requestBody)
        statusCode = entry.statusCode
        responseHeaders = entry.responseHeaders
        responseBody = entry.responseBody
        finishedAt = entry.startedAt.addingTimeInterval(entry.time / 1000)
        state = .completed
    }

    var harEntry: HAREntry? {
        guard !isTunnel, let statusCode else { return nil }
        let time = (finishedAt ?? startedAt).timeIntervalSince(startedAt) * 1000
        return HAREntry(startedAt: startedAt, time: time, method: method, url: url, requestHeaders: requestHeaders,
                        requestBody: requestBody, statusCode: statusCode, responseHeaders: responseHeaders, responseBody: responseBody)
    }
}

/// Formatting helpers for bodies shown in the UI and the editor.
enum BodyFormatter {
    /// Indents JSON without turning it into values first, so numbers (like -0.7) and key order
    /// stay exactly as the server sent them. Returns nil when the data isn't JSON.
    static func prettyJSON(_ data: Data) -> String? {
        guard !data.isEmpty, (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil else { return nil }
        return reindent([UInt8](data))
    }

    private static func reindent(_ bytes: [UInt8]) -> String {
        let quote: UInt8 = 34, backslash: UInt8 = 92, space: UInt8 = 32
        let whitespace: Set<UInt8> = [32, 9, 10, 13]
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + bytes.count / 3)
        var depth = 0
        var inString = false
        var escaped = false
        func newline() {
            out.append(10)
            out.append(contentsOf: repeatElement(space, count: depth * 2))
        }
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if inString {
                out.append(byte)
                if escaped { escaped = false } else if byte == backslash { escaped = true } else if byte == quote { inString = false }
            } else if whitespace.contains(byte) {
                // Dropped; added back where it belongs.
            } else if byte == quote {
                inString = true
                out.append(byte)
            } else if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") {
                out.append(byte)
                var next = i + 1
                while next < bytes.count, whitespace.contains(bytes[next]) { next += 1 }
                let closer = byte == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")
                if next < bytes.count, bytes[next] == closer {
                    out.append(closer) // {} and [] stay on one line
                    i = next
                } else {
                    depth += 1
                    newline()
                }
            } else if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") {
                depth = max(0, depth - 1)
                newline()
                out.append(byte)
            } else if byte == UInt8(ascii: ",") {
                out.append(byte)
                newline()
            } else if byte == UInt8(ascii: ":") {
                out.append(byte)
                out.append(space)
            } else {
                out.append(byte)
            }
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func prettyJSON(_ text: String) -> String? {
        prettyJSON(Data(text.utf8))
    }

    static func isValidJSON(_ text: String) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) != nil
    }

    /// Readable text for any body (JSON is pretty-printed, binary is summarized).
    static func displayText(_ data: Data, maxBytes: Int = 1_000_000) -> String {
        if data.isEmpty { return "" }
        let slice = data.count > maxBytes ? data.prefix(maxBytes) : data
        if let pretty = prettyJSON(Data(slice)) { return pretty }
        if let text = String(data: slice, encoding: .utf8) {
            return data.count > maxBytes ? text + "\n\n… (showing the first \(maxBytes / 1000) KB)" : text
        }
        return "Binary data (\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)))"
    }
}
