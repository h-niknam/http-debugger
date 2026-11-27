import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOTLS

/// Handles one client connection: plain HTTP proxy requests, CONNECT tunnels, and
/// decrypted HTTPS requests (when `target` is set).
final class ProxyHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    struct Target {
        let host: String
        let port: Int
    }

    static let decoderName = "httpdebugger.decoder"
    static let encoderName = "httpdebugger.encoder"
    static let handlerName = "httpdebugger.proxy"

    static func installHTTPHandlers(on channel: Channel, server: ProxyServer, target: Target?) throws {
        let sync = channel.pipeline.syncOperations
        try sync.addHandler(ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .dropBytes)), name: decoderName)
        try sync.addHandler(HTTPResponseEncoder(), name: encoderName)
        try sync.addHandler(ProxyHandler(server: server, target: target), name: handlerName)
    }

    private let server: ProxyServer
    private let target: Target?
    private var context: ChannelHandlerContext?
    private var clientAddress = "unknown"
    private var currentHead: HTTPRequestHead?
    private var currentBody: ByteBuffer?
    private var connectHead: HTTPRequestHead?
    private var queue: [(HTTPRequestHead, ByteBuffer)] = []
    private var busy = false
    private var tooLarge = false

    init(server: ProxyServer, target: Target?) {
        self.server = server
        self.target = target
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        clientAddress = context.channel.remoteAddress?.ipAddress ?? "unknown"
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            if target == nil, head.method == .CONNECT {
                connectHead = head
            } else {
                currentHead = head
                currentBody = context.channel.allocator.buffer(capacity: 0)
                tooLarge = false
            }
        case .body(var chunk):
            guard connectHead == nil else { return }
            if (currentBody?.readableBytes ?? 0) + chunk.readableBytes > ProxyServer.maxRequestBodyBytes {
                tooLarge = true
            } else {
                currentBody?.writeBuffer(&chunk)
            }
        case .end:
            if let head = connectHead {
                connectHead = nil
                handleConnect(context: context, head: head)
            } else if let head = currentHead {
                let body = currentBody ?? context.channel.allocator.buffer(capacity: 0)
                currentHead = nil
                currentBody = nil
                if tooLarge {
                    respondSimple(status: .payloadTooLarge, html: SetupPages.errorPage(title: "Request too large", message: "HTTP Debugger forwards request bodies up to 100 MB."), keepAlive: false)
                    return
                }
                queue.append((head, body))
                processNext()
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    // MARK: Request queue (one request at a time, in order)

    private func processNext() {
        guard !busy, !queue.isEmpty, let context else { return }
        busy = true
        let (head, body) = queue.removeFirst()
        let eventLoop = context.eventLoop
        handle(head: head, body: body).hop(to: eventLoop).whenComplete { [weak self] result in
            guard let self, let context = self.context else { return }
            self.busy = false
            if case .success(true) = result {
                self.processNext()
            } else {
                context.close(promise: nil)
            }
        }
    }

    /// Returns whether the connection can stay open.
    private func handle(head: HTTPRequestHead, body: ByteBuffer) -> EventLoopFuture<Bool> {
        guard let context else {
            return server.httpClient.eventLoopGroup.next().makeSucceededFuture(false)
        }
        let keepAlive = head.isKeepAlive
        let uri = head.uri

        // Work out the full URL.
        var url: URL?
        if let target {
            if uri.lowercased().hasPrefix("http://") || uri.lowercased().hasPrefix("https://") {
                url = URL(string: uri)
            } else {
                let hostPart = Self.urlHost(target.host) + (target.port == 443 ? "" : ":\(target.port)")
                url = URL(string: "https://\(hostPart)\(uri.hasPrefix("/") ? uri : "/" + uri)")
            }
        } else if uri.lowercased().hasPrefix("http://") {
            url = URL(string: uri)
        } else if uri.hasPrefix("/") {
            // A normal request to the proxy port itself: the QR-code setup page.
            return serveLocal(head: head, isTLS: false, isMagicHost: false, keepAlive: keepAlive)
        }

        guard let url, let host = url.host?.lowercased() else {
            return respondSimple(status: .badRequest, html: SetupPages.errorPage(title: "Bad request", message: "HTTP Debugger couldn't read this URL."), keepAlive: false)
        }

        if host == ProxyServer.magicHost {
            return serveLocal(head: head, isTLS: url.scheme == "https", isMagicHost: true, keepAlive: keepAlive)
        }
        if isRequestToSelf(host: host, port: url.port ?? 80) {
            return serveLocal(head: head, isTLS: false, isMagicHost: false, keepAlive: keepAlive)
        }

        if target == nil, !server.isClientAllowed(clientAddress) {
            return respondSimple(status: .forbidden, html: SetupPages.needsApprovalPage(clientAddress: clientAddress), keepAlive: false)
        }

        let request = CapturedRequest(
            id: UUID(),
            startedAt: Date(),
            clientAddress: clientAddress,
            method: head.method.rawValue,
            url: url,
            headers: HTTPUtilities.fields(head.headers),
            body: Data(body.readableBytesView.prefix(ProxyServer.maxCapturedBodyBytes))
        )
        server.emit(.requestStarted(request))

        if WebSocketSupport.isUpgradeRequest(head) {
            return upgradeWebSocket(head: head, url: url, request: request)
        }
        let channel = context.channel
        let server = self.server
        let outgoing = OutgoingRequest(
            method: head.method.rawValue, url: url,
            headers: HTTPUtilities.fields(HTTPUtilities.upstreamRequestHeaders(from: head.headers)),
            body: Data(body.readableBytesView)
        )
        let promise = channel.eventLoop.makePromise(of: Bool.self)
        promise.completeWithTask {
            await server.exchange(outgoing, captured: request, sink: ChannelSink(channel: channel), keepAlive: keepAlive)
        }
        return promise.futureResult
    }

    private static func urlHost(_ host: String) -> String {
        host.contains(":") ? "[\(host)]" : host
    }

    private func isRequestToSelf(host: String, port: Int) -> Bool {
        guard let ownPort = server.port, port == ownPort else { return false }
        if host == "localhost" || NetworkInterfaces.isLoopback(host) { return true }
        if let local = context?.channel.localAddress?.ipAddress, local == host { return true }
        return NetworkInterfaces.localIPv4Addresses().contains { $0.ip == host }
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? HTTPClientError {
            switch error {
            case .connectTimeout: return "Connecting to the server timed out."
            case .readTimeout: return "The server took too long to answer."
            case .remoteConnectionClosed: return "The server closed the connection."
            default: return String(describing: error)
            }
        }
        if let error = error as? NIOConnectionError {
            return "Couldn't connect to \(error.host):\(error.port)."
        }
        return String(describing: error)
    }

    // MARK: Pages served by the proxy itself

    private func serveLocal(head: HTTPRequestHead, isTLS: Bool, isMagicHost: Bool, keepAlive: Bool) -> EventLoopFuture<Bool> {
        let uriParts = head.uri.split(separator: "?", maxSplits: 1).map(String.init)
        let path = uriParts.first ?? "/"
        let query = uriParts.count > 1 ? uriParts[1] : ""
        let normalizedPath: String = {
            if let url = URL(string: path), url.scheme != nil { return url.path.isEmpty ? "/" : url.path }
            return path
        }()
        switch normalizedPath {
        case "/cert", "/cert.crt", "/HTTPDebugger-CA.crt", "/ssl":
            server.emit(.certificateDownloaded(clientAddress: clientAddress, forApple: false))
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "application/x-x509-ca-cert")
            headers.add(name: "Content-Disposition", value: "attachment; filename=\"HTTPDebugger-CA.crt\"")
            return write(status: .ok, headers: headers, body: Data(server.authority.certificateDER), keepAlive: keepAlive)
        case "/cert.pem":
            server.emit(.certificateDownloaded(clientAddress: clientAddress, forApple: false))
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "application/x-pem-file")
            headers.add(name: "Content-Disposition", value: "attachment; filename=\"HTTPDebugger-CA.pem\"")
            return write(status: .ok, headers: headers, body: Data(server.authority.certificatePEM.utf8), keepAlive: keepAlive)
        case "/HTTPDebugger.mobileconfig", "/ios", "/profile":
            // iPhone and iPad: Safari offers to install this profile.
            server.emit(.certificateDownloaded(clientAddress: clientAddress, forApple: true))
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "application/x-apple-aspen-config")
            headers.add(name: "Content-Disposition", value: "attachment; filename=\"HTTPDebugger.mobileconfig\"")
            let profile = AppleProfile.rootCertificate(der: server.authority.certificateDER, certificateName: server.authority.commonName)
            return write(status: .ok, headers: headers, body: profile, keepAlive: keepAlive)
        case "/ping":
            return respondText("ok", keepAlive: keepAlive)
        case "/", "/setup", "/index.html":
            if isMagicHost {
                return respondSimple(status: .ok, html: SetupPages.testPage(isHTTPS: isTLS), keepAlive: keepAlive)
            }
            let userAgent = head.headers.first(name: "user-agent") ?? ""
            server.emit(.setupPageVisited(clientAddress: clientAddress, userAgent: userAgent))
            let proxyHost = context?.channel.localAddress?.ipAddress ?? NetworkInterfaces.preferredIPv4 ?? "your Mac's IP"
            // The QR codes say which steps to show; otherwise guess from the browser.
            let isApple = query.contains("os=ios") || (!query.contains("os=android") && AppleProfile.isAppleMobile(userAgent: userAgent))
            let page = SetupPages.setupPage(proxyHost: proxyHost, port: server.port ?? ProxyServer.defaultPort,
                                            certificateName: server.authority.commonName, isApple: isApple)
            return respondSimple(status: .ok, html: page, keepAlive: keepAlive)
        default:
            return respondSimple(status: .notFound, html: SetupPages.errorPage(title: "Not found", message: "HTTP Debugger has no page at \(normalizedPath)."), keepAlive: keepAlive)
        }
    }

    // MARK: Writing helpers

    @discardableResult
    private func respondSimple(status: HTTPResponseStatus, html: String, keepAlive: Bool) -> EventLoopFuture<Bool> {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "text/html; charset=utf-8")
        headers.add(name: "Cache-Control", value: "no-store")
        return write(status: status, headers: headers, body: Data(html.utf8), keepAlive: keepAlive)
    }

    private func respondText(_ text: String, keepAlive: Bool) -> EventLoopFuture<Bool> {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "text/plain; charset=utf-8")
        return write(status: .ok, headers: headers, body: Data(text.utf8), keepAlive: keepAlive)
    }

    private func write(status: HTTPResponseStatus, headers: HTTPHeaders, body: Data?, keepAlive: Bool) -> EventLoopFuture<Bool> {
        var headers = headers
        if !keepAlive { headers.replaceOrAdd(name: "Connection", value: "close") }
        if !headers.contains(name: "content-length") {
            headers.add(name: "Content-Length", value: "\(body?.count ?? 0)")
        }
        return write(status: status, headers: headers, body: body).map { keepAlive }
    }

    private func write(status: HTTPResponseStatus, headers: HTTPHeaders, body: Data?) -> EventLoopFuture<Void> {
        guard let context else {
            return server.httpClient.eventLoopGroup.next().makeFailedFuture(ChannelError.ioOnClosedChannel)
        }
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        if let body, !body.isEmpty {
            context.write(wrapOutboundOut(.body(.byteBuffer(context.channel.allocator.buffer(bytes: body)))), promise: nil)
        }
        return context.writeAndFlush(wrapOutboundOut(.end(nil)))
    }

    // MARK: WebSocket

    /// Connects to the real server, forwards the upgrade, then relays the frames both
    /// ways untouched while recording the messages.
    private func upgradeWebSocket(head: HTTPRequestHead, url: URL, request: CapturedRequest) -> EventLoopFuture<Bool> {
        guard let context else { return server.httpClient.eventLoopGroup.next().makeSucceededFuture(false) }
        let channel = context.channel
        let eventLoop = context.eventLoop
        let server = self.server
        if let rule = server.rules.match(method: head.method.rawValue, url: url).block {
            server.emit(.rulesApplied(id: request.id, rules: [AppliedRule(rule, summary: "Blocked by your rule “\(rule.name)”. The app got a network error.")]))
            server.emit(.requestFailed(id: request.id, message: "Blocked by your rule “\(rule.name)”.", finishedAt: Date()))
            return eventLoop.makeSucceededFuture(false)
        }
        let isTLS = url.scheme == "https" || url.scheme == "wss"
        let host = url.host ?? ""
        let port = url.port ?? (isTLS ? 443 : 80)
        let reader = UpgradeResponseReader()
        channel.setOption(ChannelOptions.autoRead, value: false).whenComplete { _ in }

        return WebSocketSupport.connect(host: host, port: port, tls: isTLS ? server.clientTLSContext : nil, isTLS: isTLS, reader: reader, eventLoop: eventLoop)
            .flatMap { peer in
                peer.writeAndFlush(ByteBuffer(string: WebSocketSupport.upstreamRequest(head: head, url: url)))
                    .flatMap { reader.head }
                    .map { (peer, $0) }
            }
            .flatMap { [weak self] (peer: Channel, upstream: UpgradeResponseReader.Head) -> EventLoopFuture<Bool> in
                server.emit(.requestFinished(id: request.id, response: CapturedResponse(
                    statusCode: upstream.status, headers: upstream.headers, body: Data(), bodyTruncated: false, finishedAt: Date()
                )))
                guard let self, upstream.status == 101 else {
                    peer.close(promise: nil)
                    var headers = HTTPHeaders()
                    for field in upstream.headers where !["content-length", "transfer-encoding", "connection"].contains(field.name.lowercased()) {
                        headers.add(name: field.name, value: field.value)
                    }
                    guard let self else { return eventLoop.makeSucceededFuture(false) }
                    return self.write(status: HTTPResponseStatus(statusCode: upstream.status), headers: headers, body: nil, keepAlive: false).map { _ in false }
                }
                return Self.removeHTTPHandlers(from: channel)
                    .flatMap { channel.writeAndFlush(upstream.raw) }
                    .flatMapThrowing {
                        let (local, remote) = GlueHandler.matchedPair()
                        try channel.pipeline.syncOperations.addHandler(WebSocketObserver(server: server, transactionID: request.id, direction: .sent))
                        try channel.pipeline.syncOperations.addHandler(local)
                        try peer.pipeline.syncOperations.addHandler(WebSocketObserver(server: server, transactionID: request.id, direction: .received))
                        try peer.pipeline.syncOperations.addHandler(remote)
                        reader.startForwarding()
                        channel.setOption(ChannelOptions.autoRead, value: true).whenComplete { _ in }
                        channel.read()
                        return true
                    }
            }
            .flatMapError { [weak self] error in
                server.emit(.requestFailed(id: request.id, message: Self.describe(error), finishedAt: Date()))
                guard let self else { return eventLoop.makeSucceededFuture(false) }
                return self.respondSimple(status: .badGateway, html: SetupPages.errorPage(title: "Couldn't open the WebSocket", message: Self.describe(error)), keepAlive: false)
                    .map { _ in false }
            }
    }

    // MARK: CONNECT (HTTPS)

    private func handleConnect(context: ChannelHandlerContext, head: HTTPRequestHead) {
        guard let (host, port) = Self.parseAuthority(head.uri) else {
            respondSimple(status: .badRequest, html: SetupPages.errorPage(title: "Bad request", message: "Invalid CONNECT target."), keepAlive: false)
                .whenComplete { _ in context.close(promise: nil) }
            return
        }
        guard server.isClientAllowed(clientAddress) else {
            respondSimple(status: .forbidden, html: SetupPages.needsApprovalPage(clientAddress: clientAddress), keepAlive: false)
                .whenComplete { _ in context.close(promise: nil) }
            return
        }
        let channel = context.channel
        // Pause reading until the pipeline is rebuilt for TLS or tunneling.
        channel.setOption(ChannelOptions.autoRead, value: false).whenComplete { _ in }

        if let reason = server.tunnelReason(for: host, port: port) {
            openTunnel(context: context, host: host, port: port, reason: reason)
        } else {
            startDecrypting(context: context, host: host, port: port)
        }
    }

    static func parseAuthority(_ authority: String) -> (String, Int)? {
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return nil }
            let host = String(authority[authority.index(after: authority.startIndex)..<close])
            let rest = authority[authority.index(after: close)...]
            let port = rest.hasPrefix(":") ? Int(rest.dropFirst()) ?? 443 : 443
            return (host, port)
        }
        let parts = authority.split(separator: ":")
        guard let hostPart = parts.first, !hostPart.isEmpty else { return nil }
        let port = parts.count > 1 ? Int(parts[1]) ?? 443 : 443
        return (String(hostPart), port)
    }

    private func sendConnectEstablished(_ context: ChannelHandlerContext) -> EventLoopFuture<Void> {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Length", value: "0")
        let head = HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        return context.writeAndFlush(wrapOutboundOut(.end(nil)))
    }

    private static func removeHTTPHandlers(from channel: Channel) -> EventLoopFuture<Void> {
        channel.pipeline.removeHandler(name: encoderName)
            .flatMap { channel.pipeline.removeHandler(name: decoderName) }
            .flatMap { channel.pipeline.removeHandler(name: handlerName) }
    }

    private func startDecrypting(context: ChannelHandlerContext, host: String, port: Int) {
        let channel = context.channel
        let server = self.server
        let client = clientAddress
        let sslContext: NIOSSLContext
        do {
            sslContext = try server.authority.serverContext(for: host)
        } catch {
            respondSimple(status: .internalServerError, html: SetupPages.errorPage(title: "Certificate error", message: String(describing: error)), keepAlive: false)
                .whenComplete { _ in channel.close(promise: nil) }
            return
        }
        sendConnectEstablished(context)
            .flatMap { Self.removeHTTPHandlers(from: channel) }
            .flatMapThrowing {
                let sync = channel.pipeline.syncOperations
                try sync.addHandler(NIOSSLServerHandler(context: sslContext))
                try sync.addHandler(TLSObserver(server: server, host: host, client: client))
                try ProxyHandler.installHTTPHandlers(on: channel, server: server, target: Target(host: host, port: port))
            }
            .whenComplete { result in
                switch result {
                case .success:
                    channel.setOption(ChannelOptions.autoRead, value: true).whenComplete { _ in }
                    channel.read()
                case .failure:
                    channel.close(promise: nil)
                }
            }
    }

    private func openTunnel(context: ChannelHandlerContext, host: String, port: Int, reason: TunnelReason) {
        let channel = context.channel
        let server = self.server
        let client = clientAddress
        ClientBootstrap(group: context.eventLoop)
            .connectTimeout(.seconds(15))
            .connect(host: host, port: port)
            .whenComplete { [weak self] result in
                guard let self, let context = self.context else {
                    if case .success(let peer) = result { peer.close(promise: nil) }
                    channel.close(promise: nil)
                    return
                }
                switch result {
                case .failure(let error):
                    self.respondSimple(status: .badGateway, html: SetupPages.errorPage(title: "Couldn't reach \(host)", message: Self.describe(error)), keepAlive: false)
                        .whenComplete { _ in channel.close(promise: nil) }
                case .success(let peer):
                    server.emit(.tunnelOpened(id: UUID(), host: host, port: port, clientAddress: client, reason: reason, at: Date()))
                    self.sendConnectEstablished(context)
                        .flatMap { Self.removeHTTPHandlers(from: channel) }
                        .flatMapThrowing {
                            let (local, remote) = GlueHandler.matchedPair()
                            try channel.pipeline.syncOperations.addHandler(local)
                            try peer.pipeline.syncOperations.addHandler(remote)
                        }
                        .whenComplete { result in
                            switch result {
                            case .success:
                                channel.setOption(ChannelOptions.autoRead, value: true).whenComplete { _ in }
                                channel.read()
                            case .failure:
                                peer.close(promise: nil)
                                channel.close(promise: nil)
                            }
                        }
                }
            }
    }
}

/// Watches the TLS handshake to learn whether the device trusts our certificate.
final class TLSObserver: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = NIOAny

    private let server: ProxyServer
    private let host: String
    private let client: String
    private var handshakeDone = false
    private var reported = false

    init(server: ProxyServer, host: String, client: String) {
        self.server = server
        self.host = host
        self.client = client
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? TLSUserEvent, case .handshakeCompleted = event {
            handshakeDone = true
            server.reportCertificateTrusted(host: host, client: client)
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !handshakeDone, !reported, let sslError = error as? NIOSSLError, case .handshakeFailed = sslError {
            reported = true
            server.reportCertificateRejected(host: host, client: client)
        }
        context.close(promise: nil)
    }
}
