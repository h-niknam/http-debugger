import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL

enum WebSocketSupport {
    static func isUpgradeRequest(_ head: HTTPRequestHead) -> Bool {
        head.headers["upgrade"].contains { $0.lowercased().contains("websocket") }
    }

    struct MissingTLS: Error, CustomStringConvertible {
        var description: String { "HTTP Debugger couldn't set up TLS for this WebSocket." }
    }

    static func connect(host: String, port: Int, tls: NIOSSLContext?, isTLS: Bool, reader: UpgradeResponseReader, eventLoop: EventLoop) -> EventLoopFuture<Channel> {
        if isTLS, tls == nil { return eventLoop.makeFailedFuture(MissingTLS()) }
        return ClientBootstrap(group: eventLoop)
            .connectTimeout(.seconds(15))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let tls {
                        let serverName = isIPAddress(host) ? nil : host
                        try channel.pipeline.syncOperations.addHandler(NIOSSLClientHandler(context: tls, serverHostname: serverName))
                    }
                    try channel.pipeline.syncOperations.addHandler(reader)
                }
            }
            .connect(host: host, port: port)
    }

    /// The upgrade request as the real server should see it. Compression is not
    /// offered, so every frame stays readable.
    static func upstreamRequest(head: HTTPRequestHead, url: URL) -> String {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var target = components?.percentEncodedPath ?? "/"
        if target.isEmpty { target = "/" }
        if let query = components?.percentEncodedQuery, !query.isEmpty { target += "?" + query }
        var host = url.host ?? ""
        if host.contains(":") { host = "[\(host)]" }
        if let port = url.port { host += ":\(port)" }

        var text = "\(head.method.rawValue) \(target) HTTP/1.1\r\nHost: \(host)\r\n"
        let skipped: Set<String> = ["host", "proxy-connection", "proxy-authorization", "keep-alive", "sec-websocket-extensions", "content-length", "transfer-encoding", "te", "trailer"]
        for (name, value) in head.headers where !skipped.contains(name.lowercased()) {
            text += "\(name): \(value)\r\n"
        }
        return text + "\r\n"
    }

    static func isIPAddress(_ host: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, host, &v4) == 1 || inet_pton(AF_INET6, host, &v6) == 1
    }
}

/// Reads the server's answer to the upgrade request, then (once told to) passes every
/// following byte on untouched.
final class UpgradeResponseReader: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    struct Head {
        let status: Int
        let headers: [HeaderField]
        /// The response head exactly as the server sent it.
        let raw: ByteBuffer
    }

    struct BadResponse: Error, CustomStringConvertible {
        var description: String { "The server sent an invalid answer to the WebSocket upgrade." }
    }

    private var context: ChannelHandlerContext?
    private var promise: EventLoopPromise<Head>?
    private var headFuture: EventLoopFuture<Head>?
    private var buffer = ByteBuffer()
    private var parsed = false
    private var forwarding = false

    /// Available once the handler is in a pipeline.
    var head: EventLoopFuture<Head> { headFuture! }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        let promise = context.eventLoop.makePromise(of: Head.self)
        self.promise = promise
        headFuture = promise.futureResult
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if forwarding {
            context.fireChannelRead(data)
            return
        }
        var chunk = unwrapInboundIn(data)
        buffer.writeBuffer(&chunk)
        guard !parsed else { return }
        let bytes = Array(buffer.readableBytesView)
        guard let end = Self.headerEnd(in: bytes) else {
            if bytes.count > 64 * 1024 { fail(BadResponse()) }
            return
        }
        parsed = true
        guard let raw = buffer.readSlice(length: end) else { return fail(BadResponse()) }
        let lines = String(decoding: bytes[0..<end], as: UTF8.self).components(separatedBy: "\r\n")
        let statusParts = lines.first?.split(separator: " ") ?? []
        guard statusParts.count >= 2, let status = Int(statusParts[1]) else { return fail(BadResponse()) }
        var headers: [HeaderField] = []
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers.append(HeaderField(name: String(line[..<colon]), value: line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
        complete(.success(Head(status: status, headers: headers, raw: raw)))
    }

    /// Call once the relay is set up: sends on any bytes that arrived after the head.
    func startForwarding() {
        guard let context, !forwarding else { return }
        forwarding = true
        if buffer.readableBytes > 0 {
            let rest = buffer
            buffer.clear()
            context.fireChannelRead(wrapInboundOut(rest))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(ChannelError.eof)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if forwarding {
            context.fireErrorCaught(error)
        } else {
            fail(error)
            context.close(promise: nil)
        }
    }

    private func fail(_ error: Error) {
        complete(.failure(error))
    }

    private func complete(_ result: Result<Head, Error>) {
        guard let promise else { return }
        self.promise = nil
        promise.completeWith(result)
    }

    static func headerEnd(in bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for i in 0...(bytes.count - 4) where bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10 {
            return i + 4
        }
        return nil
    }
}

/// Watches the bytes going one way and reports each WebSocket message. Never changes them.
final class WebSocketObserver: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private let server: ProxyServer
    private let transactionID: UUID
    private let direction: WebSocketMessage.Direction
    private var parser = WebSocketFrameParser()

    init(server: ProxyServer, transactionID: UUID, direction: WebSocketMessage.Direction) {
        self.server = server
        self.transactionID = transactionID
        self.direction = direction
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        for message in parser.feed(buffer.readableBytesView) {
            server.emit(.webSocketMessage(id: transactionID, message: WebSocketMessage(
                direction: direction, kind: message.kind, payload: message.payload, size: message.size, at: Date()
            )))
        }
        context.fireChannelRead(data)
    }
}

/// Turns a stream of WebSocket frames (RFC 6455) into whole messages.
public struct WebSocketFrameParser {
    public struct Message: Equatable {
        public let kind: WebSocketMessage.Kind
        public let payload: Data
        public let size: Int
    }

    /// Frames bigger than this are counted but not kept.
    static let maxFramePayload = 1 << 20
    /// Only the start of each message is kept for display.
    static let maxStoredPayload = 256 * 1024

    private var buffer: [UInt8] = []
    private var skipping = 0
    private var fragmentKind: WebSocketMessage.Kind?
    private var fragmentData = Data()
    private var fragmentSize = 0

    public init() {}

    public mutating func feed<Bytes: Collection>(_ bytes: Bytes) -> [Message] where Bytes.Element == UInt8 {
        buffer.append(contentsOf: bytes)
        var messages: [Message] = []
        var index = 0
        while true {
            if skipping > 0 {
                let count = min(skipping, buffer.count - index)
                index += count
                skipping -= count
                if skipping > 0 { break }
                continue
            }
            let available = buffer.count - index
            guard available >= 2 else { break }
            let first = buffer[index]
            let second = buffer[index + 1]
            var length = Int(second & 0x7F)
            var headerLength = 2
            if length == 126 {
                guard available >= 4 else { break }
                length = Int(buffer[index + 2]) << 8 | Int(buffer[index + 3])
                headerLength = 4
            } else if length == 127 {
                guard available >= 10 else { break }
                var value: UInt64 = 0
                for offset in 2..<10 { value = value << 8 | UInt64(buffer[index + offset]) }
                length = Int(min(value, UInt64(Int32.max)))
                headerLength = 10
            }
            let masked = second & 0x80 != 0
            let maskStart = index + headerLength
            if masked { headerLength += 4 }
            guard available >= headerLength else { break }
            let fin = first & 0x80 != 0
            let opcode = first & 0x0F

            if length > Self.maxFramePayload {
                index += headerLength
                skipping = length
                handle(fin: fin, opcode: opcode, payload: [], size: length, into: &messages)
                continue
            }
            guard available >= headerLength + length else { break }
            let start = index + headerLength
            var payload = Array(buffer[start..<(start + length)])
            if masked {
                for i in 0..<payload.count { payload[i] ^= buffer[maskStart + i % 4] }
            }
            index = start + length
            handle(fin: fin, opcode: opcode, payload: payload, size: length, into: &messages)
        }
        buffer.removeFirst(index)
        return messages
    }

    private mutating func handle(fin: Bool, opcode: UInt8, payload: [UInt8], size: Int, into messages: inout [Message]) {
        switch opcode {
        case 0x1, 0x2:
            let kind: WebSocketMessage.Kind = opcode == 0x1 ? .text : .binary
            if fin {
                messages.append(Message(kind: kind, payload: Data(payload.prefix(Self.maxStoredPayload)), size: size))
            } else {
                fragmentKind = kind
                fragmentData = Data(payload.prefix(Self.maxStoredPayload))
                fragmentSize = size
            }
        case 0x0:
            guard let kind = fragmentKind else { return }
            if fragmentData.count < Self.maxStoredPayload {
                fragmentData.append(contentsOf: payload.prefix(Self.maxStoredPayload - fragmentData.count))
            }
            fragmentSize += size
            if fin {
                messages.append(Message(kind: kind, payload: fragmentData, size: fragmentSize))
                fragmentKind = nil
                fragmentData = Data()
                fragmentSize = 0
            }
        case 0x8:
            messages.append(Message(kind: .close, payload: Data(payload), size: size))
        default:
            break // ping and pong
        }
    }
}
