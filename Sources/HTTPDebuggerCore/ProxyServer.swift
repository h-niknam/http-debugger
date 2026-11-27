import AsyncHTTPClient
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL

/// The HTTP/HTTPS proxy that devices send their traffic through.
public final class ProxyServer: @unchecked Sendable {
    public struct Options: Sendable, Equatable {
        public var port: Int
        /// Listen on every network interface so phones on Wi-Fi can connect.
        /// Off by default: USB, emulators and simulators only need localhost.
        public var allowNetworkDevices: Bool
        /// HTTPS hosts that are never decrypted.
        public var bypassHosts: [String]

        public init(port: Int = ProxyServer.defaultPort, allowNetworkDevices: Bool = false, bypassHosts: [String] = ProxyServer.defaultBypassHosts) {
            self.port = port
            self.allowNetworkDevices = allowNetworkDevices
            self.bypassHosts = bypassHosts
        }
    }

    /// Charles uses 8888, Proxyman 9090, Blender's add-on 9876: stay clear of them.
    public static let defaultPort = 9988
    /// A made-up host the proxy answers itself, used for test pages.
    public static let magicHost = "httpdebugger.test"
    /// System services that pin certificates; decrypting them only causes errors.
    public static let defaultBypassHosts = [
        "*.apple.com", "*.icloud.com", "*.mzstatic.com", "*.apple-cloudkit.com",
        "*.icloud-content.com", "*.cdn-apple.com", "*.push.apple.com",
    ]
    /// How long a host stays undecrypted after a device rejected our certificate.
    static let untrustedRetryInterval: TimeInterval = 10 * 60
    static let maxCapturedBodyBytes = 5 * 1024 * 1024
    static let maxRequestBodyBytes = 100 * 1024 * 1024

    public let authority: CertificateAuthority
    public let rules: RuleBook
    let httpClient: HTTPClient
    private let group: MultiThreadedEventLoopGroup
    private let onEvent: @Sendable (ProxyEvent) -> Void
    private let lock = NIOLock()
    private var serverChannel: Channel?
    private var currentOptions = Options()
    private var boundPort: Int?
    private var approvedClients: Set<String> = []
    private var deniedClients: Set<String> = []
    private var pendingClients: Set<String> = []
    private var untrustedHosts: [String: Date] = [:]
    /// When not empty, only these HTTPS hosts are decrypted; the rest pass through untouched.
    private var decryptOnly: [HostPortPattern] = []
    private var pausedExchanges: [UUID: (pause: BreakpointPause, continuation: CheckedContinuation<BreakpointDecision, Never>)] = [:]
    /// TLS settings for connections we open to real servers ourselves (WebSockets).
    let clientTLSContext: NIOSSLContext?

    public init(authority: CertificateAuthority, rules: RuleBook, onEvent: @escaping @Sendable (ProxyEvent) -> Void) {
        self.authority = authority
        self.rules = rules
        self.onEvent = onEvent
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: max(2, System.coreCount / 2))
        var configuration = HTTPClient.Configuration(
            certificateVerification: .fullVerification,
            redirectConfiguration: .disallow,
            timeout: .init(connect: .seconds(15), read: .seconds(300)),
            decompression: .disabled
        )
        // Never route our own upstream requests through a proxy (that could be us).
        configuration.proxy = nil
        self.httpClient = HTTPClient(eventLoopGroupProvider: .shared(group), configuration: configuration)
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.applicationProtocols = ["http/1.1"]
        self.clientTLSContext = try? NIOSSLContext(configuration: tls)
    }

    // MARK: Lifecycle

    /// Starts listening. Tries the next few ports if the requested one is busy.
    /// Returns the port actually used.
    @discardableResult
    public func start(options: Options) async throws -> Int {
        await stop()
        lock.withLock { currentOptions = options }
        let host = options.allowNetworkDevices ? "0.0.0.0" : "127.0.0.1"
        var lastError: Error?
        for port in options.port..<(options.port + 10) {
            do {
                let channel = try await makeBootstrap().bind(host: host, port: port).get()
                lock.withLock {
                    serverChannel = channel
                    boundPort = port
                }
                return port
            } catch {
                lastError = error
            }
        }
        throw lastError ?? ChannelError.inappropriateOperationForState
    }

    public func stop() async {
        resumeAllBreakpoints()
        let channel: Channel? = lock.withLock {
            let channel = serverChannel
            serverChannel = nil
            boundPort = nil
            return channel
        }
        try? await channel?.close().get()
    }

    /// Stops the proxy and releases its threads. The server can't be used afterwards.
    public func shutdown() async {
        await stop()
        try? await httpClient.shutdown()
        try? await group.shutdownGracefully()
    }

    public var port: Int? { lock.withLock { boundPort } }
    public var options: Options { lock.withLock { currentOptions } }

    private func makeBootstrap() -> ServerBootstrap {
        ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
            .childChannelInitializer { [weak self] channel in
                guard let self else { return channel.close() }
                return channel.eventLoop.makeCompletedFuture {
                    try ProxyHandler.installHTTPHandlers(on: channel, server: self, target: nil)
                }
            }
    }

    // MARK: Devices on the network

    /// Loopback clients (USB via adb, emulators, simulators, this Mac) are always allowed.
    func isClientAllowed(_ client: String) -> Bool {
        if NetworkInterfaces.isLoopback(client) { return true }
        let (allowed, shouldAsk) = lock.withLock { () -> (Bool, Bool) in
            if approvedClients.contains(client) { return (true, false) }
            if deniedClients.contains(client) { return (false, false) }
            let isNew = pendingClients.insert(client).inserted
            return (false, isNew)
        }
        if shouldAsk {
            emit(.deviceNeedsApproval(clientAddress: client))
        }
        return allowed
    }

    public func approve(client: String) {
        lock.withLock {
            approvedClients.insert(client)
            deniedClients.remove(client)
            pendingClients.remove(client)
        }
    }

    public func deny(client: String) {
        lock.withLock {
            deniedClients.insert(client)
            approvedClients.remove(client)
            pendingClients.remove(client)
        }
    }

    public var approvedDevices: [String] {
        lock.withLock { approvedClients.sorted() }
    }

    // MARK: Decrypt or tunnel

    /// Only decrypt HTTPS for these hosts. Empty means every host. Applies to new connections.
    public func setDecryptOnly(_ patterns: [HostPortPattern]) {
        lock.withLock { decryptOnly = patterns }
    }

    func tunnelReason(for host: String, port: Int) -> TunnelReason? {
        let host = host.lowercased()
        if host == Self.magicHost { return nil }
        let options = self.options
        if options.bypassHosts.contains(where: { Self.hostMatches(pattern: $0, host: host) }) {
            return .bypassList
        }
        let only = lock.withLock { decryptOnly }
        if !only.isEmpty, !only.contains(where: { $0.matches(host: host, port: port) }) {
            return .notInDecryptList
        }
        let untrustedSince: Date? = lock.withLock { untrustedHosts[host] }
        if let since = untrustedSince {
            if Date().timeIntervalSince(since) < Self.untrustedRetryInterval {
                return .certificateNotTrusted
            }
            _ = lock.withLock { untrustedHosts.removeValue(forKey: host) }
        }
        return nil
    }

    static func hostMatches(pattern: String, host: String) -> Bool {
        let pattern = pattern.lowercased()
        if pattern.hasPrefix("*.") {
            let suffix = String(pattern.dropFirst(1)) // ".apple.com"
            return host.hasSuffix(suffix) || host == String(pattern.dropFirst(2))
        }
        return Glob.matches(pattern: pattern, text: host)
    }

    func reportCertificateRejected(host: String, client: String) {
        lock.withLock { untrustedHosts[host.lowercased()] = Date() }
        emit(.certificateRejected(host: host, clientAddress: client))
    }

    func reportCertificateTrusted(host: String, client: String) {
        emit(.certificateTrusted(host: host, clientAddress: client))
    }

    /// Hosts that are currently passed through because a device didn't trust the certificate.
    public var untrustedHostList: [String] {
        lock.withLock { untrustedHosts.keys.sorted() }
    }

    /// Try decrypting every host again (after the user fixed their app's config).
    public func retryUntrustedHosts() {
        lock.withLock { untrustedHosts.removeAll() }
    }

    // MARK: Breakpoints

    /// Holds a request or response until the app calls `resume(_:with:)`.
    func pause(_ pause: BreakpointPause) async -> BreakpointDecision {
        await withCheckedContinuation { continuation in
            lock.withLock { pausedExchanges[pause.id] = (pause, continuation) }
            emit(.breakpointHit(pause))
        }
    }

    public func resume(_ pauseID: UUID, with decision: BreakpointDecision) {
        let entry = lock.withLock { pausedExchanges.removeValue(forKey: pauseID) }
        entry?.continuation.resume(returning: decision)
    }

    /// Lets every paused request continue unchanged (used when the proxy stops).
    public func resumeAllBreakpoints() {
        let entries = lock.withLock { () -> [(pause: BreakpointPause, continuation: CheckedContinuation<BreakpointDecision, Never>)] in
            let all = Array(pausedExchanges.values)
            pausedExchanges.removeAll()
            return all
        }
        for entry in entries { entry.continuation.resume(returning: .proceed(entry.pause)) }
    }

    // MARK: Repeat

    /// Sends a request from HTTP Debugger itself (Repeat / Edit and Repeat). Rules apply,
    /// and it shows up in the traffic list like any other request. Returns its ID.
    @discardableResult
    public func replay(method: String, url: URL, headers: [HeaderField], body: Data) async -> UUID {
        let captured = CapturedRequest(id: UUID(), startedAt: Date(), clientAddress: "HTTP Debugger", method: method.uppercased(),
                                       url: url, headers: headers, body: body.prefix(Self.maxCapturedBodyBytes))
        emit(.requestStarted(captured))
        var httpHeaders = HTTPHeaders()
        for field in headers { httpHeaders.add(name: field.name, value: field.value) }
        let outgoing = OutgoingRequest(method: method.uppercased(), url: url,
                                       headers: HTTPUtilities.fields(HTTPUtilities.upstreamRequestHeaders(from: httpHeaders)), body: body)
        _ = await exchange(outgoing, captured: captured, sink: NullSink(), keepAlive: true)
        return captured.id
    }

    func emit(_ event: ProxyEvent) {
        onEvent(event)
    }
}
