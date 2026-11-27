import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1

/// A request on its way to the server.
struct OutgoingRequest: Sendable {
    var method: String
    var url: URL
    var headers: [HeaderField]
    var body: Data
}

/// Where a response goes: the device's connection, or nowhere (Repeat).
protocol ResponseSink: Sendable {
    func head(status: Int, headers: [HeaderField]) async throws
    func body(_ buffer: ByteBuffer) async throws
    func end() async throws
    /// Close without answering, so the app sees a network error.
    func drop() async
}

struct ChannelSink: ResponseSink {
    let channel: Channel

    func head(status: Int, headers: [HeaderField]) async throws {
        var httpHeaders = HTTPHeaders()
        for field in headers { httpHeaders.add(name: field.name, value: field.value) }
        let head = HTTPResponseHead(version: .http1_1, status: HTTPResponseStatus(statusCode: status), headers: httpHeaders)
        try await channel.writeAndFlush(HTTPServerResponsePart.head(head)).get()
    }

    func body(_ buffer: ByteBuffer) async throws {
        try await channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(buffer))).get()
    }

    func end() async throws {
        try await channel.writeAndFlush(HTTPServerResponsePart.end(nil)).get()
    }

    func drop() async {
        try? await channel.close().get()
    }
}

/// Used by Repeat: the response is only recorded in the traffic list.
struct NullSink: ResponseSink {
    func head(status: Int, headers: [HeaderField]) async throws {}
    func body(_ buffer: ByteBuffer) async throws {}
    func end() async throws {}
    func drop() async {}
}

struct ResponseTooLarge: Error, CustomStringConvertible {
    var description: String { "The response is too large to change (over 100 MB)." }
}

extension ProxyServer {
    /// Runs one request through the rules and delivers the response to `sink`.
    /// Returns whether the client connection can be reused.
    func exchange(_ request: OutgoingRequest, captured: CapturedRequest, sink: ResponseSink, keepAlive: Bool) async -> Bool {
        let id = captured.id
        let isHEAD = request.method.uppercased() == "HEAD"
        let match = rules.match(method: request.method, url: request.url)

        // Block
        if let rule = match.block {
            emit(.rulesApplied(id: id, rules: [AppliedRule(rule, summary: "Blocked by your rule “\(rule.name)”. The app got a network error.")]))
            emit(.requestFailed(id: id, message: "Blocked by your rule “\(rule.name)”.", finishedAt: Date()))
            await sink.drop()
            return false
        }

        // Map Local
        if let rule = match.mapLocal {
            return await respondMapped(rule, id: id, sink: sink, isHEAD: isHEAD, keepAlive: keepAlive)
        }

        // Map Remote, request rewrites, request breakpoint
        var outgoing = request
        var applied: [AppliedRule] = []
        if let rule = match.mapRemote, let url = rule.remoteURL(for: outgoing.url) {
            outgoing.url = url
            applied.append(AppliedRule(rule, summary: "Sent to \(url.absoluteString) by your rule “\(rule.name)”."))
        }
        var requestMessage = EditableMessage(headers: outgoing.headers, body: outgoing.body)
        for rule in match.rewrites where rule.rewrites.contains(where: { $0.target == .request }) {
            RewriteAction.apply(rule.rewrites, target: .request, to: &requestMessage)
            applied.append(AppliedRule(rule, summary: "Request changed by your rule “\(rule.name)”."))
        }
        outgoing.headers = requestMessage.headers
        outgoing.body = requestMessage.body

        if let rule = match.breakpoint, rule.pauseRequest {
            if !applied.isEmpty {
                emit(.rulesApplied(id: id, rules: applied))
                applied = []
            }
            let pause = BreakpointPause(transactionID: id, ruleID: rule.id, ruleName: rule.name, stage: .request,
                                        method: outgoing.method, url: outgoing.url.absoluteString, statusCode: 0,
                                        headers: outgoing.headers, body: outgoing.body)
            switch await self.pause(pause) {
            case .abort:
                return await abort(id: id, rule: rule, sink: sink)
            case .proceed(let edited):
                outgoing.method = edited.method.isEmpty ? outgoing.method : edited.method.uppercased()
                if let url = URL(string: edited.url), url.host != nil { outgoing.url = url }
                outgoing.headers = edited.headers
                outgoing.body = edited.body
                applied.append(AppliedRule(rule, summary: "Request paused at your breakpoint “\(rule.name)”."))
            }
        }
        if !applied.isEmpty { emit(.rulesApplied(id: id, rules: applied)) }

        let responseRewrites = match.rewrites.filter { $0.rewrites.contains { $0.target == .response } }
        let responseBreakpoint = match.breakpoint.flatMap { $0.pauseResponse ? $0 : nil }
        let mustBuffer = !responseRewrites.isEmpty || responseBreakpoint != nil

        var sentHead = false
        do {
            var upstream = HTTPClientRequest(url: outgoing.url.absoluteString)
            upstream.method = HTTPMethod(rawValue: outgoing.method)
            upstream.headers = HTTPUtilities.headersToSend(outgoing.headers)
            if !outgoing.body.isEmpty || ["POST", "PUT", "PATCH"].contains(outgoing.method.uppercased()) {
                upstream.body = .bytes(ByteBuffer(bytes: outgoing.body))
            }
            let response = try await httpClient.execute(upstream, deadline: .now() + .minutes(30))

            if !mustBuffer {
                // Stream the response straight through.
                var headers = HTTPUtilities.fields(HTTPUtilities.downstreamResponseHeaders(from: response.headers))
                if isHEAD, !headers.contains(where: { $0.name.lowercased() == "content-length" }) {
                    headers.append(HeaderField(name: "Content-Length", value: "0"))
                }
                if !keepAlive { headers.append(HeaderField(name: "Connection", value: "close")) }
                try await sink.head(status: Int(response.status.code), headers: headers)
                sentHead = true

                var captured = Data()
                var truncated = false
                for try await chunk in response.body {
                    if captured.count < Self.maxCapturedBodyBytes {
                        captured.append(contentsOf: chunk.readableBytesView.prefix(Self.maxCapturedBodyBytes - captured.count))
                        if captured.count >= Self.maxCapturedBodyBytes { truncated = true }
                    } else {
                        truncated = true
                    }
                    if !isHEAD { try await sink.body(chunk) }
                }
                try await sink.end()
                let display = HTTPUtilities.displayBody(captured, contentEncoding: response.headers.first(name: "content-encoding"))
                emit(.requestFinished(id: id, response: CapturedResponse(
                    statusCode: Int(response.status.code), headers: HTTPUtilities.fields(response.headers),
                    body: display, bodyTruncated: truncated, finishedAt: Date()
                )))
                return keepAlive
            }

            // Read the whole response so rules (or the user) can change it.
            var raw = Data()
            for try await chunk in response.body {
                raw.append(contentsOf: chunk.readableBytesView)
                if raw.count > Self.maxRequestBodyBytes { throw ResponseTooLarge() }
            }
            let encoding = response.headers.first(name: "content-encoding")
            let decoded = HTTPUtilities.displayBody(raw, contentEncoding: encoding)
            let wasDecoded = encoding != nil && decoded != raw
            let headers = HTTPUtilities.fields(HTTPUtilities.downstreamResponseHeaders(from: response.headers)).filter {
                let name = $0.name.lowercased()
                return name != "content-length" && !(wasDecoded && name == "content-encoding")
            }
            var message = EditableMessage(status: Int(response.status.code), headers: headers, body: decoded)
            var later: [AppliedRule] = []
            for rule in responseRewrites {
                RewriteAction.apply(rule.rewrites, target: .response, to: &message)
                later.append(AppliedRule(rule, summary: "Response changed by your rule “\(rule.name)”."))
            }
            if let rule = responseBreakpoint {
                if !later.isEmpty {
                    emit(.rulesApplied(id: id, rules: later))
                    later = []
                }
                let pause = BreakpointPause(transactionID: id, ruleID: rule.id, ruleName: rule.name, stage: .response,
                                            method: outgoing.method, url: outgoing.url.absoluteString, statusCode: message.status,
                                            headers: message.headers, body: message.body)
                switch await self.pause(pause) {
                case .abort:
                    return await abort(id: id, rule: rule, sink: sink)
                case .proceed(let edited):
                    message = EditableMessage(status: edited.statusCode, headers: edited.headers, body: edited.body)
                    later.append(AppliedRule(rule, summary: "Response paused at your breakpoint “\(rule.name)”."))
                }
            }
            if !later.isEmpty { emit(.rulesApplied(id: id, rules: later)) }

            var out = message.headers.filter { !["content-length", "transfer-encoding", "connection"].contains($0.name.lowercased()) }
            out.append(HeaderField(name: "Content-Length", value: "\(message.body.count)"))
            if !keepAlive { out.append(HeaderField(name: "Connection", value: "close")) }
            try await sink.head(status: message.status, headers: out)
            sentHead = true
            if !isHEAD, !message.body.isEmpty { try await sink.body(ByteBuffer(bytes: message.body)) }
            try await sink.end()
            emit(.requestFinished(id: id, response: CapturedResponse(
                statusCode: message.status, headers: out, body: message.body.prefix(Self.maxCapturedBodyBytes),
                bodyTruncated: message.body.count > Self.maxCapturedBodyBytes, finishedAt: Date()
            )))
            return keepAlive
        } catch {
            let message = ProxyHandler.describe(error)
            emit(.requestFailed(id: id, message: message, finishedAt: Date()))
            if sentHead { return false }
            let html = Data(SetupPages.errorPage(title: "Couldn't reach \(outgoing.url.host ?? "the server")", message: message).utf8)
            try? await sink.head(status: 502, headers: [
                HeaderField(name: "Content-Type", value: "text/html; charset=utf-8"),
                HeaderField(name: "Content-Length", value: "\(html.count)"),
                HeaderField(name: "Connection", value: "close"),
            ])
            try? await sink.body(ByteBuffer(bytes: html))
            try? await sink.end()
            return false
        }
    }

    private func respondMapped(_ rule: ProxyRule, id: UUID, sink: ResponseSink, isHEAD: Bool, keepAlive: Bool) async -> Bool {
        let body = Data(rule.body.utf8)
        let skipped: Set<String> = ["content-length", "transfer-encoding", "content-encoding", "connection", "keep-alive"]
        var headers = rule.headers.filter { !$0.name.isEmpty && !skipped.contains($0.name.lowercased()) }
        headers.append(HeaderField(name: "Content-Length", value: "\(body.count)"))
        headers.append(HeaderField(name: "X-Map-Local", value: rule.name.isEmpty ? "rule" : rule.name))
        if !keepAlive { headers.append(HeaderField(name: "Connection", value: "close")) }

        emit(.rulesApplied(id: id, rules: [AppliedRule(rule, summary: "Answered by your rule “\(rule.name)”. The real server wasn't contacted.")]))
        do {
            try await sink.head(status: rule.statusCode, headers: headers)
            if !isHEAD, !body.isEmpty { try await sink.body(ByteBuffer(bytes: body)) }
            try await sink.end()
        } catch {
            emit(.requestFailed(id: id, message: ProxyHandler.describe(error), finishedAt: Date()))
            return false
        }
        emit(.requestFinished(id: id, response: CapturedResponse(
            statusCode: rule.statusCode, headers: headers, body: body, bodyTruncated: false, finishedAt: Date()
        )))
        return keepAlive
    }

    private func abort(id: UUID, rule: ProxyRule, sink: ResponseSink) async -> Bool {
        emit(.rulesApplied(id: id, rules: [AppliedRule(rule, summary: "Aborted at your breakpoint “\(rule.name)”.")]))
        emit(.requestFailed(id: id, message: "Aborted at a breakpoint.", finishedAt: Date()))
        await sink.drop()
        return false
    }
}
