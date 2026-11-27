import Foundation
import HTTPDebuggerCore

// A headless version of the proxy: handy for CI, scripts and testing.
//
//   httpdebugger-proxy [--port 9988] [--rules rules.json] [--data ~/.httpdebugger] [--network]

func value(after flag: String) -> String? {
    guard let index = CommandLine.arguments.firstIndex(of: flag), index + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[index + 1]
}

let port = Int(value(after: "--port") ?? "") ?? ProxyServer.defaultPort
let expandedData = URL(fileURLWithPath: ((value(after: "--data") ?? "~/.httpdebugger") as NSString).expandingTildeInPath)
let rulesPath = value(after: "--rules")
let allowNetwork = CommandLine.arguments.contains("--network")

let store = FileCertificateStore(directory: expandedData)
let authority = try CertificateAuthority.loadOrCreate(store: store, deviceName: Host.current().localizedName ?? "Mac")
let rules = RuleBook(rules: rulesPath.map { RuleFile.load(from: URL(fileURLWithPath: $0)) } ?? [])

/// Lets the event handler reach the server it belongs to.
final class ServerBox: @unchecked Sendable { var server: ProxyServer? }
let box = ServerBox()

let formatter = ISO8601DateFormatter()
let server = ProxyServer(authority: authority, rules: rules) { event in
    let time = formatter.string(from: Date())
    switch event {
    case .requestStarted(let request):
        print("\(time) → \(request.method) \(request.url.absoluteString) [\(request.clientAddress)]")
    case .requestFinished(_, let response):
        print("\(time) ← \(response.statusCode) \(response.body.count) bytes")
    case .rulesApplied(_, let applied):
        for rule in applied { print("\(time) ★ \(rule.summary)") }
    case .breakpointHit(let pause):
        // There's no editor here, so breakpoints continue right away.
        print("\(time) ‖ breakpoint “\(pause.ruleName)” (\(pause.stage.rawValue)) continues unchanged in the CLI")
        box.server?.resume(pause.id, with: .proceed(pause))
    case .webSocketMessage(_, let message):
        let arrow = message.direction == .sent ? "↑" : "↓"
        let text = message.kind == .text ? String(decoding: message.payload.prefix(200), as: UTF8.self) : "\(message.kind.rawValue), \(message.size) bytes"
        print("\(time) \(arrow) ws \(text)")
    case .requestFailed(_, let message, _):
        print("\(time) ✗ \(message)")
    case .tunnelOpened(_, let host, let port, _, let reason, _):
        print("\(time) ⇄ tunnel \(host):\(port) (\(reason.rawValue))")
    case .certificateTrusted(let host, let client):
        print("\(time) ✓ \(client) trusts the certificate (\(host))")
    case .certificateRejected(let host, let client):
        print("\(time) ! \(client) rejected the certificate for \(host)")
    case .setupPageVisited(let client, _):
        print("\(time) setup page opened by \(client)")
    case .certificateDownloaded(let client, _):
        print("\(time) certificate downloaded by \(client)")
    case .deviceNeedsApproval(let client):
        print("\(time) \(client) wants to connect (start with --network and approve in the app)")
    }
    fflush(stdout)
}
box.server = server

let actualPort = try await server.start(options: ProxyServer.Options(port: port, allowNetworkDevices: allowNetwork))
print("HTTP Debugger proxy listening on \(allowNetwork ? "0.0.0.0" : "127.0.0.1"):\(actualPort)")
print("Certificate: \(store.directory.appendingPathComponent("HTTPDebugger-CA.pem").path)")
print("Rules: \(rules.all.count)")
fflush(stdout)

signal(SIGINT, SIG_IGN)
let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
source.setEventHandler {
    Task {
        await server.shutdown()
        exit(0)
    }
}
source.resume()

while true {
    try await Task.sleep(nanoseconds: 3_600_000_000_000)
}
