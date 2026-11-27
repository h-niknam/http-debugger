import Foundation
import NIOConcurrencyHelpers

/// A single HTTP header, kept as an ordered name/value pair.
public struct HeaderField: Codable, Hashable, Sendable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// What a rule does to matching requests.
public enum RuleKind: String, Codable, CaseIterable, Sendable {
    /// Answer with your own response; the server is never contacted.
    case mapLocal
    /// Send the request to a different server.
    case mapRemote
    /// Change headers, body or status on the way through.
    case rewrite
    /// Pause so the user can edit the request or response by hand.
    case breakpoint
    /// Fail the request as if there were no internet.
    case block
}

/// One change made by a Rewrite rule.
public struct RewriteAction: Codable, Hashable, Identifiable, Sendable {
    public enum Target: String, Codable, CaseIterable, Sendable { case request, response }
    public enum Kind: String, Codable, CaseIterable, Sendable { case setHeader, removeHeader, replaceBody, setStatus }

    public var id: UUID
    public var target: Target
    public var kind: Kind
    /// Header name, text to find, or status code.
    public var key: String
    /// Header value or replacement text.
    public var value: String

    public init(id: UUID = UUID(), target: Target, kind: Kind, key: String = "", value: String = "") {
        self.id = id
        self.target = target
        self.kind = kind
        self.key = key
        self.value = value
    }
}

/// The parts of a request or response a rule can change.
public struct EditableMessage: Equatable, Sendable {
    public var status: Int
    public var headers: [HeaderField]
    public var body: Data

    public init(status: Int = 0, headers: [HeaderField], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

extension RewriteAction {
    /// Applies the actions meant for `target` to `message`, in order.
    public static func apply(_ actions: [RewriteAction], target: Target, to message: inout EditableMessage) {
        for action in actions where action.target == target {
            let key = action.key.trimmingCharacters(in: .whitespaces)
            switch action.kind {
            case .setHeader:
                guard !key.isEmpty else { continue }
                message.headers.removeAll { $0.name.caseInsensitiveCompare(key) == .orderedSame }
                message.headers.append(HeaderField(name: key, value: action.value))
            case .removeHeader:
                message.headers.removeAll { $0.name.caseInsensitiveCompare(key) == .orderedSame }
            case .replaceBody:
                guard !action.key.isEmpty, let text = String(data: message.body, encoding: .utf8) else { continue }
                message.body = Data(text.replacingOccurrences(of: action.key, with: action.value).utf8)
            case .setStatus:
                if target == .response, let code = Int(key), (100...599).contains(code) {
                    message.status = code
                }
            }
        }
    }
}

/// A rule: which requests it matches, and what it does to them.
public struct ProxyRule: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var kind: RuleKind
    /// HTTP method to match, or `nil` for any method.
    public var method: String?
    /// URL pattern. `*` matches anything. A pattern without `://` matches any scheme.
    public var urlPattern: String
    /// When false, the query string is ignored while matching.
    public var matchQuery: Bool
    public var createdAt: Date

    // Map Local
    public var statusCode: Int
    public var headers: [HeaderField]
    public var body: String
    // Map Remote
    public var destination: String
    // Rewrite
    public var rewrites: [RewriteAction]
    // Breakpoint
    public var pauseRequest: Bool
    public var pauseResponse: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        isEnabled: Bool = true,
        kind: RuleKind = .mapLocal,
        method: String? = nil,
        urlPattern: String,
        matchQuery: Bool = false,
        statusCode: Int = 200,
        headers: [HeaderField] = [HeaderField(name: "Content-Type", value: "application/json")],
        body: String = "",
        destination: String = "",
        rewrites: [RewriteAction] = [],
        pauseRequest: Bool = false,
        pauseResponse: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.kind = kind
        self.method = method
        self.urlPattern = urlPattern
        self.matchQuery = matchQuery
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.destination = destination
        self.rewrites = rewrites
        self.pauseRequest = pauseRequest
        self.pauseResponse = pauseResponse
        self.createdAt = createdAt
    }

    // Rules files from v0.1 only have Map Local fields, so everything else is optional.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        kind = try c.decodeIfPresent(RuleKind.self, forKey: .kind) ?? .mapLocal
        method = try c.decodeIfPresent(String.self, forKey: .method)
        urlPattern = try c.decode(String.self, forKey: .urlPattern)
        matchQuery = try c.decodeIfPresent(Bool.self, forKey: .matchQuery) ?? false
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        statusCode = try c.decodeIfPresent(Int.self, forKey: .statusCode) ?? 200
        headers = try c.decodeIfPresent([HeaderField].self, forKey: .headers) ?? []
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        destination = try c.decodeIfPresent(String.self, forKey: .destination) ?? ""
        rewrites = try c.decodeIfPresent([RewriteAction].self, forKey: .rewrites) ?? []
        pauseRequest = try c.decodeIfPresent(Bool.self, forKey: .pauseRequest) ?? false
        pauseResponse = try c.decodeIfPresent(Bool.self, forKey: .pauseResponse) ?? true
    }

    /// Returns true when this rule applies to the given request.
    public func matches(method requestMethod: String, url: URL) -> Bool {
        guard isEnabled else { return false }
        if let method, !method.isEmpty, method.uppercased() != requestMethod.uppercased() {
            return false
        }
        let pattern = Self.normalizedPattern(urlPattern)
        let useQuery = matchQuery || pattern.contains("?")
        let target = Self.matchableString(for: url, includeQuery: useQuery)
        return Glob.matches(pattern: pattern, text: target)
    }

    /// Map Remote: where a matching request goes. The scheme, host and port come from
    /// `destination`; the path is kept unless `destination` has one; the query is kept.
    public func remoteURL(for url: URL) -> URL? {
        var raw = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if !raw.contains("://") { raw = "\(url.scheme ?? "https")://" + raw }
        guard let target = URLComponents(string: raw), let host = target.host, !host.isEmpty,
              var result = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        result.scheme = target.scheme
        result.host = host
        result.port = target.port
        if !target.percentEncodedPath.isEmpty, target.percentEncodedPath != "/" {
            result.percentEncodedPath = target.percentEncodedPath
        }
        if let query = target.percentEncodedQuery {
            result.percentEncodedQuery = query
        }
        return result.url
    }

    /// The pattern a new rule gets when it is created from a captured request.
    public static func defaultPattern(for url: URL) -> String {
        matchableString(for: url, includeQuery: false)
    }

    static func normalizedPattern(_ raw: String) -> String {
        var pattern = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pattern.contains("://") {
            pattern = "*://" + pattern
        }
        return pattern
    }

    static func matchableString(for url: URL, includeQuery: Bool) -> String {
        let scheme = (url.scheme ?? "http").lowercased()
        let host = (url.host ?? "").lowercased()
        var result = "\(scheme)://\(host)"
        if let port = url.port, !(scheme == "http" && port == 80), !(scheme == "https" && port == 443) {
            result += ":\(port)"
        }
        var path = url.path
        if path.isEmpty { path = "/" }
        result += path
        if includeQuery, let query = url.query, !query.isEmpty {
            result += "?" + query
        }
        return result
    }
}

/// A record of what a rule did to one request, shown in the app.
public struct AppliedRule: Hashable, Sendable {
    public let ruleID: UUID
    public let kind: RuleKind
    public let summary: String

    public init(_ rule: ProxyRule, summary: String) {
        self.ruleID = rule.id
        self.kind = rule.kind
        self.summary = summary
    }
}

/// Every rule that applies to one request.
public struct RuleMatch: Sendable {
    public var block: ProxyRule?
    public var mapLocal: ProxyRule?
    public var mapRemote: ProxyRule?
    public var rewrites: [ProxyRule] = []
    public var breakpoint: ProxyRule?
}

/// Case-insensitive glob matching where `*` matches any run of characters.
public enum Glob {
    public static func matches(pattern: String, text: String) -> Bool {
        let p = Array(pattern.lowercased().unicodeScalars)
        let t = Array(text.lowercased().unicodeScalars)
        var pi = 0, ti = 0
        var starIndex = -1, matchIndex = 0
        while ti < t.count {
            if pi < p.count, p[pi] != "*", p[pi] == t[ti] {
                pi += 1
                ti += 1
            } else if pi < p.count, p[pi] == "*" {
                starIndex = pi
                matchIndex = ti
                pi += 1
            } else if starIndex != -1 {
                pi = starIndex + 1
                matchIndex += 1
                ti = matchIndex
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}

/// Thread-safe holder for the rules the proxy consults on every request.
public final class RuleBook: @unchecked Sendable {
    private let lock = NIOLock()
    private var rules: [ProxyRule] = []

    public init(rules: [ProxyRule] = []) {
        self.rules = rules
    }

    public func replaceAll(_ newRules: [ProxyRule]) {
        lock.withLock { rules = newRules }
    }

    public var all: [ProxyRule] {
        lock.withLock { rules }
    }

    public func firstMatch(method: String, url: URL) -> ProxyRule? {
        lock.withLock { rules.first { $0.matches(method: method, url: url) } }
    }

    /// The first matching rule of each kind (every matching Rewrite rule), in list order.
    public func match(method: String, url: URL) -> RuleMatch {
        var result = RuleMatch()
        for rule in all where rule.matches(method: method, url: url) {
            switch rule.kind {
            case .block: if result.block == nil { result.block = rule }
            case .mapLocal: if result.mapLocal == nil { result.mapLocal = rule }
            case .mapRemote: if result.mapRemote == nil { result.mapRemote = rule }
            case .rewrite: result.rewrites.append(rule)
            case .breakpoint: if result.breakpoint == nil { result.breakpoint = rule }
            }
        }
        return result
    }
}

/// Reads and writes rules as a pretty-printed JSON file.
public enum RuleFile {
    public static func load(from url: URL) -> [ProxyRule] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([ProxyRule].self, from: data)) ?? []
    }

    public static func save(_ rules: [ProxyRule], to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(rules)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

/// Headers written as "Name: value" lines, the way the editors show them.
public enum HeaderText {
    public static func format(_ headers: [HeaderField]) -> String {
        headers.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
    }

    /// Returns the headers, or a message explaining what's wrong.
    public static func parse(_ text: String) -> Result<[HeaderField], HeaderTextError> {
        var headers: [HeaderField] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            guard let colon = trimmed.firstIndex(of: ":") else {
                return .failure(HeaderTextError(message: "Each header needs a colon, like “Content-Type: application/json”."))
            }
            let name = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return .failure(HeaderTextError(message: "A header is missing its name.")) }
            headers.append(HeaderField(name: name, value: value))
        }
        return .success(headers)
    }
}

public struct HeaderTextError: Error, Sendable {
    public let message: String
}
