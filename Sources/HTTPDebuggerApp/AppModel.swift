import AppKit
import Foundation
import HTTPDebuggerCore
import SwiftUI
import UniformTypeIdentifiers

enum SidebarItem: Hashable {
    case traffic, rules, androidPhone, androidEmulator, iPhone, simulator, mac
}

/// What the rule editor sheet is editing.
struct RuleDraft: Identifiable {
    var id: UUID
    var isNew: Bool
    var kind: RuleKind
    var name: String
    var method: String // "" means any
    var urlPattern: String
    var matchQuery: Bool
    var statusCode: String
    var headersText: String
    var body: String
    var destination: String
    var rewrites: [RewriteAction]
    var pauseRequest: Bool
    var pauseResponse: Bool
    var isEnabled: Bool
    var createdAt: Date
    /// The real request this rule was created from, for the Map Remote preview.
    var exampleURL: URL?

    static func blank(_ kind: RuleKind) -> RuleDraft {
        RuleDraft(
            id: UUID(), isNew: true, kind: kind, name: "", method: "", urlPattern: "https://api.example.com/v1/*",
            matchQuery: false, statusCode: "200", headersText: "Content-Type: application/json", body: "{\n  \"ok\": true\n}",
            destination: "", rewrites: [RewriteAction(target: .response, kind: .replaceBody)],
            pauseRequest: false, pauseResponse: true, isEnabled: true, createdAt: Date(), exampleURL: nil
        )
    }
}

/// What the Edit and Repeat sheet is editing.
struct ComposeDraft: Identifiable {
    var id = UUID()
    var method: String
    var url: String
    var headersText: String
    var body: String
    /// A body that isn't text is sent unchanged.
    var binaryBody: Data?
}

/// Progress of the one-click Android setup for a device.
struct AndroidSetupState {
    var startedAt = Date()
    var isWorking = false
    var trafficRouted = false
    var certificatePushed = false
    var settingsOpened = false
    var error: String?
}

@MainActor
final class AppModel: ObservableObject {
    enum ProxyStatus: Equatable {
        case stopped
        case starting
        case running(port: Int)
        case failed(String)
    }

    static let maxTransactions = 5000

    // Proxy
    @Published private(set) var status: ProxyStatus = .stopped
    @Published var allowNetworkDevices: Bool {
        didSet {
            UserDefaults.standard.set(allowNetworkDevices, forKey: "allowNetworkDevices")
            Task { await restartProxy() }
        }
    }

    // Traffic
    @Published private(set) var transactions: [Transaction] = []
    /// What the list shows: newest first, after the search, the URL filter and the toggles.
    @Published private(set) var filteredTransactions: [Transaction] = []
    @Published var selectedTransactionID: Transaction.ID?
    /// The URL filter at the bottom of the list.
    @Published var filterText = "" { didSet { refilter() } }
    /// The search in the toolbar. It looks inside headers and bodies too.
    @Published var searchText = "" { didSet { scheduleSearch() } }
    @Published var showChangedOnly = false { didSet { refilter() } }
    @Published var hideTunnels = false { didSet { refilter() } }

    // HTTPS decryption
    /// When on (and the list isn't empty), only these hosts are decrypted.
    @Published var decryptOnlyEnabled: Bool {
        didSet {
            UserDefaults.standard.set(decryptOnlyEnabled, forKey: "decryptOnlyEnabled")
            applyDecryptList()
        }
    }
    @Published private(set) var decryptOnlyHosts: [HostPortPattern] {
        didSet {
            UserDefaults.standard.set(decryptOnlyHosts.map(\.text), forKey: "decryptOnlyHosts")
            applyDecryptList()
        }
    }

    // Rules
    @Published var rules: [ProxyRule] = [] {
        didSet {
            ruleBook.replaceAll(rules)
            saveRules()
        }
    }
    @Published var editorDraft: RuleDraft?
    @Published var composeDraft: ComposeDraft?
    /// Requests and responses paused at a breakpoint, oldest first.
    @Published private(set) var breakpointQueue: [BreakpointPause] = []
    @Published var alertMessage: String?

    // Navigation
    @Published var sidebarSelection: SidebarItem? = .traffic

    // Devices and setup progress
    @Published private(set) var pendingDevices: [String] = []
    @Published private(set) var approvedDevices: [String] = []
    @Published private(set) var untrustedHosts: [String] = []
    @Published private(set) var setupPageVisitors: Set<String> = []
    /// Wi-Fi devices that are iPhones or iPads (from their browser, or because they took the iPhone profile).
    @Published private(set) var appleClients: Set<String> = []
    @Published private(set) var certificateDownloaders: Set<String> = []
    /// Clients that loaded https://httpdebugger.test, with the time: proof the certificate is trusted.
    @Published private(set) var verifiedClients: [String: Date] = [:]
    @Published private(set) var androidDevices: [AndroidDevice] = []
    @Published var androidSetup: [String: AndroidSetupState] = [:]
    @Published private(set) var simulators: [IOSSimulator] = []
    @Published var simulatorSetupDone: Set<String> = []
    @Published var simulatorMessage: String?
    @Published private(set) var macTrustsCertificate = false
    @Published private(set) var systemProxyOn = false
    @Published var macMessage: String?

    let authority: CertificateAuthority
    let ruleBook = RuleBook()
    let adb = ADBService()
    let simulatorService = SimulatorService()
    let macCertificates = MacCertificateService()
    let systemProxy = SystemProxyService()
    private var server: ProxyServer!
    private var indexByID: [UUID: Int] = [:]
    /// The search that is applied (typing is debounced), and which requests matched it.
    private var activeSearch: TextSearch?
    private var searchHits: [UUID: Bool] = [:]
    private var searchTask: Task<Void, Never>?
    private let eventBuffer = EventBuffer()
    private var flushTimer: Timer?
    private var configuredAndroidSerials: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "configuredAndroidSerials") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "configuredAndroidSerials") }
    }

    init() {
        allowNetworkDevices = UserDefaults.standard.bool(forKey: "allowNetworkDevices")
        decryptOnlyEnabled = UserDefaults.standard.bool(forKey: "decryptOnlyEnabled")
        decryptOnlyHosts = (UserDefaults.standard.stringArray(forKey: "decryptOnlyHosts") ?? []).compactMap(HostPortPattern.init)
        AppPaths.moveDataFromOldName()
        do {
            let store = FileCertificateStore(directory: AppPaths.certificateDirectory)
            var deviceName = Host.current().localizedName ?? "Mac"
            #if DEBUG
            deviceName = ProcessInfo.processInfo.environment["HTTPDEBUGGER_DEVICE_NAME"] ?? deviceName
            #endif
            authority = try CertificateAuthority.loadOrCreate(store: store, deviceName: deviceName)
            try Data(authority.certificateDER).write(to: AppPaths.certificateDER, options: .atomic)
        } catch {
            fatalError("HTTP Debugger couldn't create its certificate: \(error)")
        }
        rules = RuleFile.load(from: AppPaths.rulesFile)
        ruleBook.replaceAll(rules)

        let buffer = eventBuffer
        server = ProxyServer(authority: authority, rules: ruleBook) { event in
            buffer.append(event)
        }
        applyDecryptList()
        flushTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushEvents() }
        }
        systemProxyOn = systemProxy.isEnabledByUs
        Task {
            await startProxy()
            await restoreAndroidDevicesAfterRelaunch()
            await refreshMacTrust()
        }
    }

    // MARK: Proxy lifecycle

    var port: Int {
        if case .running(let port) = status { return port }
        return ProxyServer.defaultPort
    }

    var isRunning: Bool {
        if case .running = status { return true }
        return false
    }

    func startProxy() async {
        status = .starting
        do {
            let port = try await server.start(options: ProxyServer.Options(port: ProxyServer.defaultPort, allowNetworkDevices: allowNetworkDevices))
            status = .running(port: port)
        } catch {
            status = .failed("Couldn't start the proxy: \(error)")
        }
    }

    func stopProxy() async {
        await server.stop()
        breakpointQueue.removeAll()
        status = .stopped
    }

    func restartProxy() async {
        await stopProxy()
        await startProxy()
    }

    // MARK: Events from the proxy

    private func flushEvents() {
        let events = eventBuffer.drain()
        guard !events.isEmpty else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["HTTPDEBUGGER_LOG_EVENTS"] != nil {
            for event in events { print(Date().formatted(date: .omitted, time: .standard), event) }
            fflush(stdout)
        }
        #endif
        for event in events { apply(event) }
        trimIfNeeded()
        refilter()
    }

    private func apply(_ event: ProxyEvent) {
        // A request that changed must be searched again.
        switch event {
        case .requestFinished(let id, _), .requestFailed(let id, _, _), .webSocketMessage(let id, _):
            searchHits[id] = nil
        default:
            break
        }
        switch event {
        case .requestStarted(let request):
            let transaction = Transaction(
                id: request.id, startedAt: request.startedAt, method: request.method, url: request.url,
                clientAddress: request.clientAddress, requestHeaders: request.headers, requestBody: request.body
            )
            indexByID[transaction.id] = transactions.count
            transactions.append(transaction)
        case .requestFinished(let id, let response):
            guard let index = indexByID[id] else { return }
            transactions[index].statusCode = response.statusCode
            transactions[index].responseHeaders = response.headers
            transactions[index].responseBody = response.body
            transactions[index].bodyTruncated = response.bodyTruncated
            transactions[index].finishedAt = response.finishedAt
            transactions[index].state = .completed
        case .requestFailed(let id, let message, let finishedAt):
            guard let index = indexByID[id] else { return }
            transactions[index].state = .failed(message)
            transactions[index].finishedAt = finishedAt
        case .rulesApplied(let id, let applied):
            guard let index = indexByID[id] else { return }
            transactions[index].appliedRules += applied
        case .breakpointHit(let pause):
            breakpointQueue.append(pause)
            NSApp.activate(ignoringOtherApps: true)
            NSApp.requestUserAttention(.informationalRequest)
        case .webSocketMessage(let id, let message):
            guard let index = indexByID[id], transactions[index].webSocketMessages.count < Transaction.maxWebSocketMessages else { return }
            transactions[index].webSocketMessages.append(message)
        case .tunnelOpened(let id, let host, let port, let client, let reason, let at):
            // Hosts left out of "Only decrypt these hosts" aren't shown at all: the user chose to ignore them.
            guard reason != .notInDecryptList else { return }
            guard reason == .certificateNotTrusted || !hideTunnels else { return }
            let url = URL(string: "https://\(host)\(port == 443 ? "" : ":\(port)")") ?? URL(string: "https://unknown")!
            var transaction = Transaction(id: id, startedAt: at, method: "CONNECT", url: url, clientAddress: client, requestHeaders: [], requestBody: Data())
            transaction.state = .tunnel(reason)
            transaction.finishedAt = at
            indexByID[id] = transactions.count
            transactions.append(transaction)
        case .certificateTrusted(let host, let client):
            if host == ProxyServer.magicHost {
                verifiedClients[client] = Date()
            }
            untrustedHosts.removeAll { $0 == host }
        case .certificateRejected(let host, _):
            if !untrustedHosts.contains(host) { untrustedHosts.append(host) }
        case .setupPageVisited(let client, let userAgent):
            setupPageVisitors.insert(client)
            if AppleProfile.isAppleMobile(userAgent: userAgent), !NetworkInterfaces.isLoopback(client) { appleClients.insert(client) }
        case .certificateDownloaded(let client, let forApple):
            certificateDownloaders.insert(client)
            if forApple, !NetworkInterfaces.isLoopback(client) { appleClients.insert(client) }
        case .deviceNeedsApproval(let client):
            if !pendingDevices.contains(client) { pendingDevices.append(client) }
        }
    }

    private func trimIfNeeded() {
        guard transactions.count > Self.maxTransactions else { return }
        let removed = transactions.prefix(transactions.count - Self.maxTransactions)
        for transaction in removed { searchHits[transaction.id] = nil }
        transactions.removeFirst(removed.count)
        indexByID = Dictionary(uniqueKeysWithValues: transactions.enumerated().map { ($1.id, $0) })
    }

    func clearTraffic() {
        transactions.removeAll()
        indexByID.removeAll()
        searchHits.removeAll()
        selectedTransactionID = nil
        refilter()
    }

    // MARK: Traffic list

    /// Waits until typing pauses, so big bodies aren't searched on every key press.
    private func scheduleSearch() {
        searchTask?.cancel()
        let search = TextSearch(searchText)
        guard search != nil else {
            applySearch(nil)
            return
        }
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            self?.applySearch(search)
        }
    }

    private func applySearch(_ search: TextSearch?) {
        guard search?.text != activeSearch?.text else { return }
        activeSearch = search
        searchHits.removeAll()
        refilter()
    }

    private func refilter() {
        let tokens = filterText.lowercased().split(separator: " ").map(String.init)
        var rows: [Transaction] = []
        rows.reserveCapacity(transactions.count)
        for transaction in transactions.reversed() {
            if showChangedOnly, !transaction.isChangedByRules { continue }
            if hideTunnels, transaction.isTunnel { continue }
            if !tokens.isEmpty, !Self.matchesFilter(transaction.filterText, tokens: tokens) { continue }
            if let search = activeSearch {
                let hit = searchHits[transaction.id] ?? transaction.matches(search)
                searchHits[transaction.id] = hit
                if !hit { continue }
            }
            rows.append(transaction)
        }
        filteredTransactions = rows
    }

    /// Every word must be in the text; `-word` must not be.
    private static func matchesFilter(_ text: String, tokens: [String]) -> Bool {
        for token in tokens {
            if token.hasPrefix("-"), token.count > 1 {
                if text.contains(token.dropFirst()) { return false }
            } else if !text.contains(token) {
                return false
            }
        }
        return true
    }

    var isSearchingOrFiltering: Bool {
        activeSearch != nil || !filterText.trimmingCharacters(in: .whitespaces).isEmpty || showChangedOnly || hideTunnels
    }

    func clearSearchAndFilter() {
        searchText = ""
        filterText = ""
        showChangedOnly = false
        hideTunnels = false
    }

    // MARK: HTTPS decryption

    /// Returns an error message, or nil when added.
    func addDecryptHost(_ text: String) -> String? {
        guard let pattern = HostPortPattern(text) else {
            return "Enter a host like api.myapp.com, *.myapp.com or localhost:8443."
        }
        if !decryptOnlyHosts.contains(pattern) {
            decryptOnlyHosts.append(pattern)
        }
        return nil
    }

    func removeDecryptHost(_ pattern: HostPortPattern) {
        decryptOnlyHosts.removeAll { $0 == pattern }
    }

    /// An empty list decrypts everything, so turning the option on never silently hides all traffic.
    private func applyDecryptList() {
        server?.setDecryptOnly(decryptOnlyEnabled ? decryptOnlyHosts : [])
    }

    var selectedTransaction: Transaction? {
        guard let id = selectedTransactionID, let index = indexByID[id], index < transactions.count else { return nil }
        return transactions[index]
    }

    func transaction(id: UUID) -> Transaction? {
        guard let index = indexByID[id], index < transactions.count else { return nil }
        return transactions[index]
    }

    func rule(id: UUID?) -> ProxyRule? {
        guard let id else { return nil }
        return rules.first { $0.id == id }
    }

    // MARK: Rules

    /// Opens the Map Local editor prefilled with the real response of a captured request.
    func beginMapLocal(_ transaction: Transaction) {
        guard !transaction.isTunnel else { return }
        if let rule = rule(id: transaction.mappedRuleID) {
            beginEditing(rule)
            return
        }
        let skipped: Set<String> = ["content-length", "transfer-encoding", "content-encoding", "connection", "keep-alive", "date", "x-map-local"]
        var headers = transaction.responseHeaders.filter { !skipped.contains($0.name.lowercased()) }
        if headers.isEmpty {
            headers = [HeaderField(name: "Content-Type", value: "application/json")]
        }
        var draft = draft(.mapLocal, from: transaction)
        draft.statusCode = String(transaction.statusCode ?? 200)
        draft.headersText = HeaderText.format(headers)
        draft.body = BodyFormatter.prettyJSON(transaction.responseBody) ?? String(data: transaction.responseBody, encoding: .utf8) ?? ""
        editorDraft = draft
    }

    /// Opens the editor for a new rule of any kind, matching this request.
    func beginRule(_ kind: RuleKind, from transaction: Transaction) {
        guard !transaction.isTunnel else { return }
        if kind == .mapLocal {
            beginMapLocal(transaction)
        } else {
            editorDraft = draft(kind, from: transaction)
        }
    }

    private func draft(_ kind: RuleKind, from transaction: Transaction) -> RuleDraft {
        var draft = RuleDraft.blank(kind)
        let path = transaction.url.path.isEmpty ? "/" : transaction.url.path
        draft.name = "\(transaction.method) \(path)"
        draft.method = transaction.method
        draft.urlPattern = ProxyRule.defaultPattern(for: transaction.url)
        draft.exampleURL = transaction.url
        return draft
    }

    func beginNewRule(_ kind: RuleKind = .mapLocal) {
        var draft = RuleDraft.blank(kind)
        draft.name = "New rule"
        editorDraft = draft
    }

    func beginEditing(_ rule: ProxyRule) {
        editorDraft = RuleDraft(
            id: rule.id, isNew: false, kind: rule.kind, name: rule.name, method: rule.method ?? "",
            urlPattern: rule.urlPattern, matchQuery: rule.matchQuery, statusCode: String(rule.statusCode),
            headersText: HeaderText.format(rule.headers), body: rule.body, destination: rule.destination,
            rewrites: rule.rewrites, pauseRequest: rule.pauseRequest, pauseResponse: rule.pauseResponse,
            isEnabled: rule.isEnabled, createdAt: rule.createdAt, exampleURL: nil
        )
    }

    /// Returns an error message, or nil when saved.
    func save(_ draft: RuleDraft) -> String? {
        let pattern = draft.urlPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return "Enter a URL to match." }
        var rule = ProxyRule(
            id: draft.id,
            name: draft.name.trimmingCharacters(in: .whitespaces).isEmpty ? pattern : draft.name,
            isEnabled: draft.isEnabled,
            kind: draft.kind,
            method: draft.method.isEmpty ? nil : draft.method,
            urlPattern: pattern,
            matchQuery: draft.matchQuery,
            createdAt: draft.createdAt
        )
        switch draft.kind {
        case .mapLocal:
            guard let status = Int(draft.statusCode.trimmingCharacters(in: .whitespaces)), (100...599).contains(status) else {
                return "Status code must be a number from 100 to 599."
            }
            switch HeaderText.parse(draft.headersText) {
            case .success(let headers): rule.headers = headers
            case .failure(let error): return error.message
            }
            rule.statusCode = status
            rule.body = draft.body
        case .mapRemote:
            rule.destination = draft.destination.trimmingCharacters(in: .whitespacesAndNewlines)
            guard rule.remoteURL(for: URL(string: "https://example.com/")!) != nil else {
                return "Enter where to send requests, like https://staging.myapp.com."
            }
        case .rewrite:
            guard !draft.rewrites.isEmpty else { return "Add at least one change." }
            for action in draft.rewrites {
                let key = action.key.trimmingCharacters(in: .whitespaces)
                switch action.kind {
                case .setHeader, .removeHeader:
                    if key.isEmpty { return "Each header change needs a header name." }
                case .replaceBody:
                    if action.key.isEmpty { return "Enter the text to find in the body." }
                case .setStatus:
                    if Int(key).map({ (100...599).contains($0) }) != true { return "Status code must be a number from 100 to 599." }
                }
            }
            rule.rewrites = draft.rewrites
        case .breakpoint:
            guard draft.pauseRequest || draft.pauseResponse else { return "Choose what to pause: the request, the response, or both." }
            rule.pauseRequest = draft.pauseRequest
            rule.pauseResponse = draft.pauseResponse
        case .block:
            break
        }
        if let index = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[index] = rule
        } else {
            rules.insert(rule, at: 0)
        }
        return nil
    }

    func setRule(_ id: UUID, enabled: Bool) {
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[index].isEnabled = enabled
    }

    func deleteRule(_ id: UUID) {
        rules.removeAll { $0.id == id }
    }

    func duplicateRule(_ rule: ProxyRule) {
        var copy = rule
        copy.id = UUID()
        copy.name = rule.name + " copy"
        copy.createdAt = Date()
        if let index = rules.firstIndex(where: { $0.id == rule.id }) {
            rules.insert(copy, at: index + 1)
        } else {
            rules.append(copy)
        }
    }

    private func saveRules() {
        try? RuleFile.save(rules, to: AppPaths.rulesFile)
    }

    // MARK: Breakpoints

    var pausedTransactionIDs: Set<UUID> { Set(breakpointQueue.map(\.transactionID)) }

    func resumeBreakpoint(_ pause: BreakpointPause, with decision: BreakpointDecision) {
        server.resume(pause.id, with: decision)
        breakpointQueue.removeAll { $0.id == pause.id }
    }

    // MARK: Repeat

    /// Sends the same request again. Rules apply, and it shows up at the top of the list.
    func repeatRequest(_ transaction: Transaction) {
        guard !transaction.isTunnel else { return }
        send(method: transaction.method, url: transaction.url, headers: transaction.requestHeaders, body: transaction.requestBody)
    }

    /// Opens Edit and Repeat, or a blank request when `transaction` is nil.
    func beginCompose(from transaction: Transaction?) {
        guard let transaction, !transaction.isTunnel else {
            composeDraft = ComposeDraft(method: "GET", url: "https://", headersText: "Accept: application/json", body: "")
            return
        }
        let skipped: Set<String> = ["host", "content-length", "proxy-connection", "connection", "accept-encoding"]
        let text = String(data: transaction.requestBody, encoding: .utf8)
        composeDraft = ComposeDraft(
            method: transaction.method,
            url: transaction.url.absoluteString,
            headersText: HeaderText.format(transaction.requestHeaders.filter { !skipped.contains($0.name.lowercased()) }),
            body: text.map { BodyFormatter.prettyJSON($0) ?? $0 } ?? "",
            binaryBody: text == nil && !transaction.requestBody.isEmpty ? transaction.requestBody : nil
        )
    }

    /// Returns an error message, or nil when sent.
    func send(_ draft: ComposeDraft) -> String? {
        let raw = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else {
            return "Enter a full URL, like https://api.myapp.com/v1/users."
        }
        let headers: [HeaderField]
        switch HeaderText.parse(draft.headersText) {
        case .success(let parsed): headers = parsed
        case .failure(let error): return error.message
        }
        let method = draft.method.trimmingCharacters(in: .whitespaces).uppercased()
        send(method: method.isEmpty ? "GET" : method, url: url, headers: headers, body: draft.binaryBody ?? Data(draft.body.utf8))
        return nil
    }

    private func send(method: String, url: URL, headers: [HeaderField], body: Data) {
        sidebarSelection = .traffic
        let server = self.server!
        Task {
            let id = await server.replay(method: method, url: url, headers: headers, body: body)
            selectedTransactionID = id
        }
    }

    // MARK: HAR

    /// Saves the requests in the list (respecting the search and filter) as a HAR file.
    func exportHAR() {
        let entries = filteredTransactions.reversed().compactMap(\.harEntry)
        guard !entries.isEmpty else {
            alertMessage = "There are no finished requests to export."
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "har") ?? .json]
        panel.nameFieldStringValue = "HTTP Debugger \(formatter.string(from: Date())).har"
        panel.message = "Export \(entries.count) request\(entries.count == 1 ? "" : "s") as a HAR file. Chrome, Charles and Proxyman can open it."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try HAR.export(entries).write(to: url, options: .atomic)
        } catch {
            alertMessage = "Couldn't save the file: \(error.localizedDescription)"
        }
    }

    /// Opens a HAR file and adds its requests to the list, so you can Map Local them.
    func importHAR() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "har") ?? .json, .json]
        panel.allowsMultipleSelection = false
        panel.message = "Open a HAR file exported from HTTP Debugger, Chrome, Charles or Proxyman."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let entries = try HAR.import(Data(contentsOf: url))
            guard !entries.isEmpty else {
                alertMessage = "This file has no requests."
                return
            }
            appendImported(entries)
        } catch {
            alertMessage = String(describing: error)
        }
    }

    func appendImported(_ entries: [HAREntry]) {
        for entry in entries {
            let transaction = Transaction(har: entry)
            indexByID[transaction.id] = transactions.count
            transactions.append(transaction)
        }
        trimIfNeeded()
        refilter()
        sidebarSelection = .traffic
    }

    // MARK: Network devices

    func approve(_ client: String) {
        server.approve(client: client)
        pendingDevices.removeAll { $0 == client }
        approvedDevices = server.approvedDevices
    }

    func deny(_ client: String) {
        server.deny(client: client)
        pendingDevices.removeAll { $0 == client }
        approvedDevices = server.approvedDevices
    }

    func retryUntrustedHosts() {
        server.retryUntrustedHosts()
        untrustedHosts.removeAll()
    }

    var lanAddress: String? { NetworkInterfaces.preferredIPv4 }

    /// The page a phone opens from the QR code. `os` picks the steps: "ios" or "android".
    func setupURL(os: String) -> String? {
        lanAddress.map { "http://\($0):\(port)/setup?os=\(os)" }
    }

    // MARK: Android

    func refreshAndroidDevices() async {
        var devices = await adb.listDevices()
        #if DEBUG
        if let only = ProcessInfo.processInfo.environment["HTTPDEBUGGER_ONLY_SERIAL"] {
            devices = devices.filter { $0.serial == only }
        }
        #endif
        androidDevices = devices
    }

    func setUpAndroid(_ device: AndroidDevice) async {
        var state = AndroidSetupState()
        state.isWorking = true
        androidSetup[device.serial] = state

        let route = await adb.routeTraffic(serial: device.serial, port: port)
        state.trafficRouted = route.ok
        if !route.ok {
            state.error = "Couldn't set the proxy: \(route.combined)"
        }
        let push = await adb.pushCertificate(serial: device.serial, localPath: AppPaths.certificateDER.path)
        state.certificatePushed = push.ok
        if !push.ok, state.error == nil {
            state.error = "Couldn't copy the certificate: \(push.combined)"
        }
        if route.ok {
            configuredAndroidSerials.insert(device.serial)
        }
        state.isWorking = false
        androidSetup[device.serial] = state
    }

    func openCertificateSettings(_ device: AndroidDevice) async {
        _ = await adb.openSettings(serial: device.serial)
        androidSetup[device.serial]?.settingsOpened = true
    }

    func openTestPage(_ device: AndroidDevice) async {
        _ = await adb.openURL(serial: device.serial, url: "https://\(ProxyServer.magicHost)/")
    }

    func removeAndroidSetup(_ device: AndroidDevice) async {
        _ = await adb.removeSetup(serial: device.serial, port: port)
        androidSetup[device.serial] = nil
        configuredAndroidSerials.remove(device.serial)
    }

    /// Verified = the device loaded the HTTPS test page after its setup started.
    func isLoopbackVerified(since date: Date) -> Bool {
        verifiedClients.contains { NetworkInterfaces.isLoopback($0.key) && $0.value >= date }
    }

    /// After a relaunch (or a crash), reconnect devices that were set up before.
    private func restoreAndroidDevicesAfterRelaunch() async {
        let serials = configuredAndroidSerials
        guard !serials.isEmpty, adb.path != nil else { return }
        await refreshAndroidDevices()
        for device in androidDevices where serials.contains(device.serial) && device.isReady {
            let route = await adb.routeTraffic(serial: device.serial, port: port)
            var state = AndroidSetupState()
            state.trafficRouted = route.ok
            state.certificatePushed = true
            androidSetup[device.serial] = state
        }
    }

    // MARK: iOS Simulator

    func refreshSimulators() async {
        simulators = await simulatorService.listSimulators()
    }

    func boot(_ simulator: IOSSimulator) async {
        simulatorMessage = "Starting \(simulator.name)…"
        let result = await simulatorService.boot(udid: simulator.udid)
        simulatorMessage = result.ok ? nil : result.combined
        await refreshSimulators()
    }

    func setUpSimulator(_ simulator: IOSSimulator) async {
        simulatorMessage = nil
        let install = await simulatorService.installCertificate(udid: simulator.udid, pemPath: AppPaths.certificatePEM.path)
        guard install.ok else {
            simulatorMessage = "Couldn't install the certificate: \(install.combined)"
            return
        }
        simulatorSetupDone.insert(simulator.udid)
        if !systemProxyOn {
            await setSystemProxy(true)
        }
    }

    func openTestPage(_ simulator: IOSSimulator) async {
        _ = await simulatorService.openURL(udid: simulator.udid, url: "https://\(ProxyServer.magicHost)/")
    }

    // MARK: This Mac

    func refreshMacTrust() async {
        macTrustsCertificate = await macCertificates.isTrusted(pemPath: AppPaths.certificatePEM.path)
    }

    func trustOnMac() async {
        macMessage = nil
        let result = await macCertificates.installAndTrust(pemPath: AppPaths.certificatePEM.path)
        if !result.ok, !result.combined.isEmpty {
            macMessage = result.combined
        }
        await refreshMacTrust()
    }

    func removeFromMac() async {
        _ = await macCertificates.remove(pemPath: AppPaths.certificatePEM.path, commonName: authority.commonName)
        await refreshMacTrust()
    }

    func setSystemProxy(_ on: Bool) async {
        macMessage = nil
        let error = on ? await systemProxy.enable(port: port) : await systemProxy.disable()
        if let error { macMessage = error }
        systemProxyOn = systemProxy.isEnabledByUs
    }

    // MARK: Quit

    /// Puts every device back to normal so nothing loses internet after HTTP Debugger quits.
    func cleanUpBeforeQuit() {
        let port = self.port
        for serial in configuredAndroidSerials {
            adb.removeSetupSync(serial: serial, port: port)
        }
        configuredAndroidSerials = []
        systemProxy.disableSync()
    }
}

/// Collects proxy events from network threads until the main thread picks them up.
final class EventBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ProxyEvent] = []

    func append(_ event: ProxyEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func drain() -> [ProxyEvent] {
        lock.lock()
        defer { lock.unlock() }
        let drained = events
        events.removeAll(keepingCapacity: true)
        return drained
    }
}
