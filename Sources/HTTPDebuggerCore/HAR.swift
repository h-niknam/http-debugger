import Foundation

/// One request/response pair, as stored in a HAR file.
public struct HAREntry: Equatable, Sendable {
    public var startedAt: Date
    /// Total time in milliseconds.
    public var time: Double
    public var method: String
    public var url: URL
    public var requestHeaders: [HeaderField]
    public var requestBody: Data
    public var statusCode: Int
    public var responseHeaders: [HeaderField]
    public var responseBody: Data

    public init(startedAt: Date, time: Double, method: String, url: URL, requestHeaders: [HeaderField], requestBody: Data,
                statusCode: Int, responseHeaders: [HeaderField], responseBody: Data) {
        self.startedAt = startedAt
        self.time = time
        self.method = method
        self.url = url
        self.requestHeaders = requestHeaders
        self.requestBody = requestBody
        self.statusCode = statusCode
        self.responseHeaders = responseHeaders
        self.responseBody = responseBody
    }
}

/// Reads and writes HAR 1.2 files (the format Chrome, Charles and Proxyman export).
public enum HAR {
    public struct InvalidFile: Error, CustomStringConvertible {
        public var description: String { "This isn't a HAR file HTTP Debugger can read." }
    }

    public static func export(_ entries: [HAREntry]) throws -> Data {
        let file = File(log: Log(
            version: "1.2",
            creator: Creator(name: "HTTP Debugger", version: "0.1"),
            entries: entries.map(Entry.init)
        ))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(file)
    }

    public static func `import`(_ data: Data) throws -> [HAREntry] {
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { throw InvalidFile() }
        return file.log.entries.compactMap { $0.entry }
    }

    // MARK: File format

    struct File: Codable { var log: Log }
    struct Log: Codable {
        var version: String?
        var creator: Creator?
        var entries: [Entry]
    }
    struct Creator: Codable {
        var name: String
        var version: String
    }
    struct NameValue: Codable {
        var name: String
        var value: String
    }
    struct PostData: Codable {
        var mimeType: String?
        var text: String?
    }
    struct Content: Codable {
        var size: Int?
        var mimeType: String?
        var text: String?
        var encoding: String?
    }
    struct Request: Codable {
        var method: String
        var url: String
        var httpVersion: String?
        var cookies: [NameValue]?
        var headers: [NameValue]?
        var queryString: [NameValue]?
        var postData: PostData?
        var headersSize: Int?
        var bodySize: Int?
    }
    struct Response: Codable {
        var status: Int
        var statusText: String?
        var httpVersion: String?
        var cookies: [NameValue]?
        var headers: [NameValue]?
        var content: Content?
        var redirectURL: String?
        var headersSize: Int?
        var bodySize: Int?
    }
    struct Timings: Codable {
        var send: Double?
        var wait: Double?
        var receive: Double?
    }
    struct Entry: Codable {
        var startedDateTime: String
        var time: Double?
        var request: Request
        var response: Response
        var cache: [String: String]?
        var timings: Timings?

        init(_ entry: HAREntry) {
            startedDateTime = HAR.dateFormatter.string(from: entry.startedAt)
            time = entry.time
            let query = URLComponents(url: entry.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let requestText = String(data: entry.requestBody, encoding: .utf8)
            request = Request(
                method: entry.method,
                url: entry.url.absoluteString,
                httpVersion: "HTTP/1.1",
                cookies: [],
                headers: entry.requestHeaders.map { NameValue(name: $0.name, value: $0.value) },
                queryString: query.map { NameValue(name: $0.name, value: $0.value ?? "") },
                postData: entry.requestBody.isEmpty ? nil : PostData(
                    mimeType: HAR.header("content-type", in: entry.requestHeaders) ?? "",
                    text: requestText ?? entry.requestBody.base64EncodedString()
                ),
                headersSize: -1,
                bodySize: entry.requestBody.count
            )
            let responseText = String(data: entry.responseBody, encoding: .utf8)
            response = Response(
                status: entry.statusCode,
                statusText: HTTPURLResponse.localizedString(forStatusCode: entry.statusCode).capitalized,
                httpVersion: "HTTP/1.1",
                cookies: [],
                headers: entry.responseHeaders.map { NameValue(name: $0.name, value: $0.value) },
                content: Content(
                    size: entry.responseBody.count,
                    mimeType: HAR.header("content-type", in: entry.responseHeaders) ?? "",
                    text: responseText ?? entry.responseBody.base64EncodedString(),
                    encoding: responseText == nil && !entry.responseBody.isEmpty ? "base64" : nil
                ),
                redirectURL: "",
                headersSize: -1,
                bodySize: entry.responseBody.count
            )
            cache = [:]
            timings = Timings(send: 0, wait: entry.time, receive: 0)
        }

        var entry: HAREntry? {
            guard let url = URL(string: request.url) else { return nil }
            var responseBody = Data()
            if let text = response.content?.text {
                if response.content?.encoding == "base64" {
                    responseBody = Data(base64Encoded: text) ?? Data()
                } else {
                    responseBody = Data(text.utf8)
                }
            }
            return HAREntry(
                startedAt: HAR.parseDate(startedDateTime) ?? Date(),
                time: time ?? 0,
                method: request.method,
                url: url,
                requestHeaders: (request.headers ?? []).map { HeaderField(name: $0.name, value: $0.value) },
                requestBody: Data((request.postData?.text ?? "").utf8),
                statusCode: response.status,
                responseHeaders: (response.headers ?? []).map { HeaderField(name: $0.name, value: $0.value) },
                responseBody: responseBody
            )
        }
    }

    static func header(_ name: String, in headers: [HeaderField]) -> String? {
        headers.first { $0.name.lowercased() == name }?.value
    }

    static let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func parseDate(_ string: String) -> Date? {
        if let date = dateFormatter.date(from: string) { return date }
        return ISO8601DateFormatter().date(from: string)
    }
}
