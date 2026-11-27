import Foundation

/// One entry in the "only decrypt these hosts" list: a host (wildcards allowed) and an optional port.
public struct HostPortPattern: Hashable, Sendable {
    /// Lowercased. May contain `*`.
    public let host: String
    /// nil means any port.
    public let port: Int?

    /// Accepts `api.myapp.com`, `*.myapp.com`, `localhost:3000`, `*:8443`, `[::1]:8443`,
    /// or a pasted URL like `https://api.myapp.com/v1/users`. Returns nil when it can't be read.
    public init?(_ text: String) {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        if let scheme = rest.range(of: "://") { rest = rest[scheme.upperBound...] }
        if let end = rest.firstIndex(where: { "/?#".contains($0) }) { rest = rest[..<end] }
        if let at = rest.lastIndex(of: "@") { rest = rest[rest.index(after: at)...] }

        var host = rest
        var portText: Substring?
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { return nil }
            host = rest[rest.index(after: rest.startIndex)..<close]
            let after = rest[rest.index(after: close)...]
            if after.hasPrefix(":") {
                portText = after.dropFirst()
            } else if !after.isEmpty {
                return nil
            }
        } else if let colon = rest.firstIndex(of: ":"), colon == rest.lastIndex(of: ":") {
            host = rest[..<colon]
            portText = rest[rest.index(after: colon)...]
        }

        if let portText, portText != "*" {
            guard let port = Int(portText), (1...65535).contains(port) else { return nil }
            self.port = port
        } else {
            self.port = nil
        }
        guard !host.isEmpty, host.allSatisfy({ $0.isLetter || $0.isNumber || "-._*:".contains($0) }) else { return nil }
        self.host = String(host)
    }

    /// How the entry is shown and saved, for example `*.myapp.com:8443`.
    public var text: String {
        (host.contains(":") ? "[\(host)]" : host) + (port.map { ":\($0)" } ?? "")
    }

    public func matches(host: String, port: Int) -> Bool {
        if let wanted = self.port, wanted != port { return false }
        return ProxyServer.hostMatches(pattern: self.host, host: host.lowercased())
    }
}

/// Case-insensitive search through text and raw bodies.
public struct TextSearch: Sendable {
    public let text: String
    /// UTF-8 of `text` with ASCII letters lowercased.
    private let needle: [UInt8]

    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        self.text = trimmed
        self.needle = trimmed.utf8.map(Self.lower)
    }

    public func matches(_ string: String) -> Bool {
        string.range(of: text, options: .caseInsensitive) != nil
    }

    /// Searches the bytes directly, so big bodies don't have to be turned into strings.
    /// ASCII letters ignore case; other characters must match exactly.
    public func matches(_ data: Data) -> Bool {
        let count = needle.count
        guard data.count >= count else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            let first = needle[0]
            let firstUpper = (97...122).contains(first) ? first - 32 : first
            var i = 0
            let last = bytes.count - count
            while i <= last {
                let byte = bytes[i]
                if byte == first || byte == firstUpper {
                    var j = 1
                    while j < count, Self.lower(bytes[i + j]) == needle[j] { j += 1 }
                    if j == count { return true }
                }
                i += 1
            }
            return false
        }
    }

    @inline(__always)
    private static func lower(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
    }
}
