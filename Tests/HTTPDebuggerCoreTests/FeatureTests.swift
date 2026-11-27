import Foundation
import NIOConcurrencyHelpers
import XCTest
@testable import HTTPDebuggerCore

/// One tiny check per feature. Nothing here touches the network.
final class FeatureTests: XCTestCase {
    private var directory: URL!
    private var server: ProxyServer!
    private let events = EventRecorder()

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let authority = try CertificateAuthority.loadOrCreate(store: FileCertificateStore(directory: directory), deviceName: "Test")
        let recorder = events
        server = ProxyServer(authority: authority, rules: RuleBook()) { recorder.append($0) }
    }

    override func tearDown() async throws {
        await server.shutdown()
        try? FileManager.default.removeItem(at: directory)
    }

    private func request(_ url: String, method: String = "GET") -> (OutgoingRequest, CapturedRequest) {
        let url = URL(string: url)!
        let captured = CapturedRequest(id: UUID(), startedAt: Date(), clientAddress: "test", method: method, url: url, headers: [], body: Data())
        return (OutgoingRequest(method: method, url: url, headers: [], body: Data()), captured)
    }

    func testMapRemoteKeepsPathAndQuery() {
        let rule = ProxyRule(name: "local", kind: .mapRemote, urlPattern: "*", destination: "http://localhost:3000")
        let url = rule.remoteURL(for: URL(string: "https://api.example.com/v1/users?id=1")!)
        XCTAssertEqual(url?.absoluteString, "http://localhost:3000/v1/users?id=1")
    }

    func testRewriteChangesHeadersBodyAndStatus() {
        var message = EditableMessage(status: 200, headers: [HeaderField(name: "X-Old", value: "1")], body: Data(#"{"premium":false}"#.utf8))
        RewriteAction.apply([
            RewriteAction(target: .response, kind: .setHeader, key: "X-New", value: "yes"),
            RewriteAction(target: .response, kind: .removeHeader, key: "x-old"),
            RewriteAction(target: .response, kind: .replaceBody, key: "false", value: "true"),
            RewriteAction(target: .response, kind: .setStatus, key: "201"),
            RewriteAction(target: .request, kind: .setHeader, key: "Ignored", value: "request only"),
        ], target: .response, to: &message)
        XCTAssertEqual(message.headers, [HeaderField(name: "X-New", value: "yes")])
        XCTAssertEqual(String(data: message.body, encoding: .utf8), #"{"premium":true}"#)
        XCTAssertEqual(message.status, 201)
    }

    func testBlockFailsTheRequest() async {
        server.rules.replaceAll([ProxyRule(name: "offline", kind: .block, urlPattern: "*")])
        let (outgoing, captured) = request("https://api.example.com/feed")
        let keepAlive = await server.exchange(outgoing, captured: captured, sink: NullSink(), keepAlive: true)
        XCTAssertFalse(keepAlive)
        XCTAssertTrue(events.all.contains { if case .requestFailed = $0 { return true }; return false })
    }

    func testBreakpointPausesUntilResumed() async throws {
        server.rules.replaceAll([ProxyRule(name: "pause", kind: .breakpoint, urlPattern: "*", pauseRequest: true, pauseResponse: false)])
        let (outgoing, captured) = request("https://api.example.com/cart", method: "POST")
        let server = self.server!
        let task = Task { await server.exchange(outgoing, captured: captured, sink: NullSink(), keepAlive: true) }

        var pause: BreakpointPause?
        for _ in 0..<200 where pause == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
            pause = events.all.compactMap { if case .breakpointHit(let p) = $0 { return p }; return nil }.first
        }
        XCTAssertEqual(pause?.method, "POST")
        server.resume(pause!.id, with: .abort)
        let keepAlive = await task.value
        XCTAssertFalse(keepAlive, "an aborted request closes the connection")
    }

    func testRepeatGoesThroughRules() async {
        server.rules.replaceAll([ProxyRule(name: "fake", urlPattern: "https://api.example.com/me", statusCode: 418, body: "teapot")])
        let id = await server.replay(method: "GET", url: URL(string: "https://api.example.com/me")!, headers: [], body: Data())
        let finished = events.all.compactMap { event -> CapturedResponse? in
            if case .requestFinished(let finishedID, let response) = event, finishedID == id { return response }
            return nil
        }
        XCTAssertEqual(finished.first?.statusCode, 418)
    }

    func testHARRoundTrip() throws {
        let entry = HAREntry(
            startedAt: Date(timeIntervalSince1970: 1_800_000_000.5), time: 42, method: "POST",
            url: URL(string: "https://api.example.com/login?x=1")!,
            requestHeaders: [HeaderField(name: "Content-Type", value: "application/json")], requestBody: Data(#"{"a":1}"#.utf8),
            statusCode: 200, responseHeaders: [HeaderField(name: "Content-Type", value: "image/png")],
            responseBody: Data([0x89, 0x50, 0x4E, 0x47, 0xFF])
        )
        XCTAssertEqual(try HAR.import(HAR.export([entry])), [entry])
    }

    func testWebSocketFramesBecomeMessages() {
        var parser = WebSocketFrameParser()
        // Masked "Hello" from the app, as in RFC 6455 section 5.7.
        let masked: [UInt8] = [0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58]
        XCTAssertEqual(parser.feed(masked).first?.payload, Data("Hello".utf8))
        // "Hel" + "lo" split into two frames, arriving in pieces.
        let fragmented: [UInt8] = [0x01, 0x03, 0x48, 0x65, 0x6C, 0x80, 0x02, 0x6C, 0x6F]
        XCTAssertTrue(parser.feed(fragmented.prefix(4)).isEmpty)
        XCTAssertEqual(parser.feed(fragmented.dropFirst(4)), [.init(kind: .text, payload: Data("Hello".utf8), size: 5)])
    }

    func testOldRulesFilesStillLoad() throws {
        let json = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"old","isEnabled":true,"urlPattern":"*","matchQuery":false,"statusCode":500,"headers":[],"body":"","createdAt":"2026-11-23T10:00:00Z"}]"#
        let file = directory.appendingPathComponent("rules.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: file)
        let rules = RuleFile.load(from: file)
        XCTAssertEqual(rules.first?.kind, .mapLocal)
        XCTAssertEqual(rules.first?.statusCode, 500)
    }

    func testOnlyDecryptTheseHosts() {
        XCTAssertNil(server.tunnelReason(for: "api.myapp.com", port: 443))
        server.setDecryptOnly(["*.myapp.com", "https://localhost:8443/v1"].compactMap(HostPortPattern.init))
        XCTAssertNil(server.tunnelReason(for: "api.myapp.com", port: 443))
        XCTAssertNil(server.tunnelReason(for: "localhost", port: 8443))
        XCTAssertEqual(server.tunnelReason(for: "localhost", port: 443), .notInDecryptList)
        XCTAssertEqual(server.tunnelReason(for: "google.com", port: 443), .notInDecryptList)
        XCTAssertNil(HostPortPattern("api.myapp.com:99999"))
    }

    func testIPhoneProfileInstallsTheRootCertificate() throws {
        let der = server.authority.certificateDER
        let data = AppleProfile.rootCertificate(der: der, certificateName: "Test CA")
        let profile = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let payload = try XCTUnwrap((profile["PayloadContent"] as? [[String: Any]])?.first)
        XCTAssertEqual(payload["PayloadType"] as? String, "com.apple.security.root")
        XCTAssertEqual(payload["PayloadContent"] as? Data, Data(der))
        XCTAssertEqual(data, AppleProfile.rootCertificate(der: der, certificateName: "Test CA"), "same certificate, same profile")
        XCTAssertTrue(AppleProfile.isAppleMobile(userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)"))
        XCTAssertFalse(AppleProfile.isAppleMobile(userAgent: "Mozilla/5.0 (Linux; Android 14)"))
    }

    func testSearchLooksInsideBodies() {
        let search = TextSearch("  User_ID ")!
        XCTAssertTrue(search.matches(Data(#"{"user_id": 42}"#.utf8)))
        XCTAssertFalse(search.matches(Data("userid".utf8)))
        XCTAssertNil(TextSearch("   "))
    }
}

final class EventRecorder: @unchecked Sendable {
    private let lock = NIOLock()
    private var events: [ProxyEvent] = []

    func append(_ event: ProxyEvent) { lock.withLock { events.append(event) } }
    var all: [ProxyEvent] { lock.withLock { events } }
}
