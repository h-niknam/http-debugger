import HTTPDebuggerCore
import SwiftUI

struct TrafficView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            TrafficBanners()
            if model.transactions.isEmpty {
                WelcomeView()
            } else {
                // Not HSplitView: on macOS 26 it counts the floating sidebar twice and pushes the
                // window content off screen.
                ResizableSplit(storageKey: "trafficListWidth", defaultLeading: 580, minLeading: 380, minTrailing: 320) {
                    VStack(spacing: 0) {
                        TrafficTable()
                            .frame(maxHeight: .infinity)
                        Divider()
                        FilterBar()
                    }
                } trailing: {
                    RequestDetailView()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Traffic")
        .searchable(text: $model.searchText, placement: .toolbar, prompt: "Search everything")
        .modifier(SearchShortcut())
        .toolbar {
            ToolbarItemGroup {
                Button {
                    if let transaction = model.selectedTransaction { model.beginMapLocal(transaction) }
                } label: {
                    Label("Map Local", systemImage: "square.and.pencil")
                }
                .help("Map Local the selected request (⌘M)")
                .disabled(model.selectedTransaction == nil || model.selectedTransaction?.isTunnel == true)

                Button {
                    if let transaction = model.selectedTransaction { model.repeatRequest(transaction) }
                } label: {
                    Label("Repeat", systemImage: "arrow.clockwise")
                }
                .help("Send the selected request again (⌘R)")
                .disabled(model.selectedTransaction == nil || model.selectedTransaction?.isTunnel == true)

                Button {
                    model.importHAR()
                } label: {
                    Label("Open HAR", systemImage: "square.and.arrow.down")
                }
                .help("Open a HAR file (⌘O)")

                Button {
                    model.exportHAR()
                } label: {
                    Label("Export HAR", systemImage: "square.and.arrow.up")
                }
                .help("Save the requests in the list as a HAR file (⇧⌘E). Respects the search and filter.")
                .disabled(model.transactions.isEmpty)

                Button {
                    model.clearTraffic()
                } label: {
                    Label("Clear", systemImage: "trash")
                }
                .help("Clear the list (⌘K)")
            }
        }
    }
}

struct TrafficTable: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let rows = model.filteredTransactions
        let paused = model.pausedTransactionIDs
        Table(rows, selection: $model.selectedTransactionID) {
            TableColumn("") { transaction in
                StatusDot(transaction: transaction, isPaused: paused.contains(transaction.id))
            }
            .width(14)
            TableColumn("Method") { transaction in
                Text(transaction.method)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(transaction.isTunnel ? .secondary : .primary)
            }
            .width(min: 50, ideal: 56, max: 90)
            TableColumn("Host") { transaction in
                Text(transaction.host).lineLimit(1).truncationMode(.middle)
            }
            .width(min: 100, ideal: 150)
            TableColumn("Path") { transaction in
                HStack(spacing: 6) {
                    ForEach(transaction.appliedKinds) { kind in
                        RuleBadge(text: kind.badge, color: kind.color)
                    }
                    if transaction.isWebSocket {
                        RuleBadge(text: "WS", color: .indigo)
                    }
                    if case .tunnel(let reason) = transaction.state {
                        Text(reason == .certificateNotTrusted ? "Not decrypted: app didn't trust the certificate" : "Not decrypted (system service)")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(transaction.pathAndQuery).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            .width(min: 140, ideal: 200)
            TableColumn("Status") { transaction in
                if paused.contains(transaction.id) {
                    Text("Paused").foregroundStyle(.orange)
                } else {
                    Text(transaction.statusText)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(statusColor(transaction))
                }
            }
            .width(min: 46, ideal: 50, max: 80)
            TableColumn("Time") { transaction in
                Text(transaction.durationText).foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 56, max: 90)
        }
        .contextMenu(forSelectionType: Transaction.ID.self) { ids in
            if let id = ids.first, let transaction = model.transaction(id: id) {
                if !transaction.isTunnel {
                    Button(transaction.isMapped ? "Edit Map Local rule…" : "Map Local…") { model.beginMapLocal(transaction) }
                    Button("Map Remote…") { model.beginRule(.mapRemote, from: transaction) }
                    Button("Rewrite…") { model.beginRule(.rewrite, from: transaction) }
                    Button("Breakpoint…") { model.beginRule(.breakpoint, from: transaction) }
                    Button("Block…") { model.beginRule(.block, from: transaction) }
                    Divider()
                    Button("Repeat") { model.repeatRequest(transaction) }
                    Button("Edit and Repeat…") { model.beginCompose(from: transaction) }
                    Divider()
                    Button("Copy URL") { Clipboard.copy(transaction.url.absoluteString) }
                    Button("Copy as cURL") { Clipboard.copy(transaction.curlCommand()) }
                    Button("Copy response body") { Clipboard.copy(BodyFormatter.displayText(transaction.responseBody)) }
                    Divider()
                    Button("Show only \(transaction.host)") { model.filterText = transaction.host }
                } else {
                    Button("Copy host") { Clipboard.copy(transaction.host) }
                }
            }
        } primaryAction: { ids in
            if let id = ids.first, let transaction = model.transaction(id: id) {
                model.beginMapLocal(transaction)
            }
        }
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView {
                    Label("No matching requests", systemImage: "magnifyingglass")
                } description: {
                    Text("Nothing in the list matches your search or filter.")
                } actions: {
                    if model.isSearchingOrFiltering {
                        Button("Show all requests") { model.clearSearchAndFilter() }
                    }
                }
            }
        }
    }

    private func statusColor(_ transaction: Transaction) -> Color {
        switch transaction.state {
        case .failed: return .red
        case .tunnel: return .secondary
        case .pending: return .secondary
        case .completed:
            guard let code = transaction.statusCode else { return .primary }
            if code >= 500 { return .red }
            if code >= 400 { return .orange }
            if code >= 300 { return .blue }
            return .primary
        }
    }
}

struct StatusDot: View {
    let transaction: Transaction
    var isPaused = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
    }

    private var color: Color {
        if isPaused { return .orange }
        if let kind = transaction.appliedKinds.first { return kind.color }
        switch transaction.state {
        case .pending: return .orange
        case .failed: return .red
        case .tunnel(let reason): return reason == .certificateNotTrusted ? .yellow : .gray.opacity(0.5)
        case .completed: return (transaction.statusCode ?? 0) >= 400 ? .orange : .green
        }
    }
}

/// ⌘F puts the cursor in the toolbar search (macOS 15 and later).
private struct SearchShortcut: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content
                .searchFocused($focused)
                .background {
                    Button("") { focused = true }
                        .keyboardShortcut("f")
                        .frame(width: 0, height: 0)
                        .opacity(0)
                }
        } else {
            content
        }
    }
}

/// The URL filter at the bottom left of the list.
struct FilterBar: View {
    @EnvironmentObject private var model: AppModel
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .foregroundStyle(model.filterText.isEmpty ? .secondary : Color.accentColor)
            TextField("Filter URL", text: $model.filterText)
                .textFieldStyle(.plain)
                .focused($focused)
                .help("Filter by URL, method or status (⌘L). Every word must match; -word hides matches.")
            if !model.filterText.isEmpty {
                Button {
                    model.filterText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
            Toggle("Changed only", isOn: $model.showChangedOnly)
                .toggleStyle(.button)
                .controlSize(.small)
                .help("Show only requests your rules changed")
            Toggle("Hide tunnels", isOn: $model.hideTunnels)
                .toggleStyle(.button)
                .controlSize(.small)
            Text("\(model.filteredTransactions.count) of \(model.transactions.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Button("") { focused = true }
                .keyboardShortcut("l")
                .frame(width: 0, height: 0)
                .opacity(0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

/// Banners for things that need the user's attention.
struct TrafficBanners: View {
    @EnvironmentObject private var model: AppModel
    @State private var showingFix = false

    var body: some View {
        VStack(spacing: 0) {
            ForEach(model.pendingDevices, id: \.self) { client in
                Banner(icon: "iphone.radiowaves.left.and.right", tint: .blue,
                       message: "A device at \(client) wants to send its traffic through HTTP Debugger.") {
                    Button("Deny") { model.deny(client) }
                    Button("Allow") { model.approve(client) }.buttonStyle(.borderedProminent)
                }
                Divider()
            }
            if !model.untrustedHosts.isEmpty {
                Banner(icon: "lock.trianglebadge.exclamationmark", tint: .orange,
                       message: "Not decrypted because the app didn't trust the certificate: \(model.untrustedHosts.prefix(3).joined(separator: ", "))\(model.untrustedHosts.count > 3 ? " and \(model.untrustedHosts.count - 3) more" : "")") {
                    Button("How to fix") { showingFix = true }
                        .popover(isPresented: $showingFix, arrowEdge: .bottom) {
                            ScrollView {
                                AndroidConfigCard(port: model.port).padding()
                            }
                            .frame(width: 560, height: 520)
                        }
                    Button("Retry") { model.retryUntrustedHosts() }
                }
                Divider()
            }
        }
    }
}

/// Shown before any traffic arrives.
struct WelcomeView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Spacer(minLength: 30)
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 40))
                    .foregroundStyle(Color.accentColor)
                Text("What do you want to debug?")
                    .font(.largeTitle).fontWeight(.semibold)
                Text("Pick a device. HTTP Debugger sets it up for you, then requests show up here.")
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 14)], spacing: 14) {
                    WelcomeCard(icon: "smartphone", title: "Android phone", subtitle: "USB or Wi-Fi", target: .androidPhone)
                    WelcomeCard(icon: "display", title: "Android emulator", subtitle: "One click", target: .androidEmulator)
                    WelcomeCard(icon: "iphone.radiowaves.left.and.right", title: "iPhone or iPad", subtitle: "Wi-Fi, a few taps", target: .iPhone)
                    WelcomeCard(icon: "iphone", title: "iOS Simulator", subtitle: "One click", target: .simulator)
                    WelcomeCard(icon: "laptopcomputer", title: "This Mac", subtitle: "Browsers and apps", target: .mac)
                }
                .frame(maxWidth: 900)
                if model.isRunning {
                    Label("Listening on 127.0.0.1:" + String(model.port), systemImage: "dot.radiowaves.left.and.right")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Button("Have a HAR file? Open it") { model.importHAR() }
                    .buttonStyle(.link)
                Spacer(minLength: 30)
            }
            .padding(30)
            .frame(maxWidth: .infinity)
        }
    }
}

struct WelcomeCard: View {
    @EnvironmentObject private var model: AppModel
    let icon: String
    let title: String
    let subtitle: String
    let target: SidebarItem
    @State private var hovering = false

    var body: some View {
        Button {
            model.sidebarSelection = target
        } label: {
            VStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 30)).foregroundStyle(Color.accentColor)
                Text(title).font(.headline)
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 130)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(hovering ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: hovering ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
