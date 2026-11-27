import HTTPDebuggerCore
import SwiftUI

struct RequestDetailView: View {
    @EnvironmentObject private var model: AppModel
    @State private var tab: Tab = .response

    enum Tab: String, CaseIterable, Identifiable {
        case request = "Request"
        case response = "Response"
        case messages = "Messages"
        var id: String { rawValue }
    }

    var body: some View {
        if let transaction = model.selectedTransaction {
            VStack(alignment: .leading, spacing: 0) {
                header(transaction)
                Divider()
                if transaction.isTunnel {
                    TunnelExplanation(transaction: transaction)
                } else {
                    ForEach(Array(transaction.appliedRules.enumerated()), id: \.offset) { _, applied in
                        Banner(icon: applied.kind.icon, tint: applied.kind.color, message: applied.summary) {
                            if let rule = model.rule(id: applied.ruleID) {
                                Button("Edit rule") { model.beginEditing(rule) }
                            }
                        }
                        Divider()
                    }
                    let tabs: [Tab] = transaction.isWebSocket ? [.request, .response, .messages] : [.request, .response]
                    let shown: Tab = tabs.contains(tab) ? tab : .response
                    Picker("", selection: $tab) {
                        ForEach(tabs) { Text($0 == .messages ? "Messages (\(transaction.webSocketMessages.count))" : $0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(12)
                    if shown == .messages {
                        WebSocketMessagesView(messages: transaction.webSocketMessages)
                    } else {
                        MessageView(
                            headers: shown == .request ? transaction.requestHeaders : transaction.responseHeaders,
                            payload: shown == .request ? transaction.requestBody : transaction.responseBody,
                            note: noteFor(transaction, tab: shown)
                        )
                        .id("\(transaction.id)-\(shown.rawValue)-\(transaction.finishedAt?.timeIntervalSince1970 ?? 0)")
                    }
                }
            }
            // Long URLs and headers wrap or truncate instead of widening the window.
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            ContentUnavailableView {
                Label("Select a request", systemImage: "cursorarrow.click.2")
            } description: {
                Text("Click a request to see it. Double-click to Map Local it.")
            }
        }
    }

    private func noteFor(_ transaction: Transaction, tab: Tab) -> String? {
        if tab == .response {
            if case .failed(let message) = transaction.state { return message }
            if model.pausedTransactionIDs.contains(transaction.id) { return "Paused at a breakpoint." }
            if case .pending = transaction.state { return "Waiting for the server…" }
            if transaction.bodyTruncated { return "Large body: only the first 5 MB is shown." }
        }
        return nil
    }

    @ViewBuilder
    private func header(_ transaction: Transaction) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(transaction.method)
                    .font(.system(.caption, design: .monospaced).weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                Text(transaction.statusText)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(transaction.durationText).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !transaction.isTunnel {
                    Button {
                        model.repeatRequest(transaction)
                    } label: {
                        Label("Repeat", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.large)
                    .help("Send this request again (⌘R)")
                    Button {
                        model.beginMapLocal(transaction)
                    } label: {
                        Label(transaction.isMapped ? "Edit rule" : "Map Local", systemImage: "square.and.pencil")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
            Text(transaction.url.absoluteString)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(3)
        }
        .padding(14)
    }
}

/// Headers plus body for a request or response.
struct MessageView: View {
    let headers: [HeaderField]
    let payload: Data
    let note: String?
    @State private var text: String = ""
    @State private var showHeaders = true

    init(headers: [HeaderField], payload: Data, note: String?) {
        self.headers = headers
        self.payload = payload
        self.note = note
        _text = State(initialValue: BodyFormatter.displayText(payload))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let note {
                Text(note).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 12)
            }
            DisclosureGroup(isExpanded: $showHeaders) {
                ScrollView {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                        ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                            GridRow {
                                Text(header.name).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                                Text(header.value).textSelection(.enabled).lineLimit(4)
                            }
                            .font(.system(size: 12, design: .monospaced))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 170)
            } label: {
                Text("Headers (\(headers.count))").font(.subheadline).fontWeight(.medium)
            }
            .padding(.horizontal, 12)

            HStack {
                Text("Body").font(.subheadline).fontWeight(.medium)
                Text(ByteCountFormatter.string(fromByteCount: Int64(payload.count), countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !text.isEmpty {
                    Button("Copy") { Clipboard.copy(text) }.controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            if text.isEmpty {
                Text("No body").foregroundStyle(.tertiary).padding(.horizontal, 12)
                Spacer()
            } else {
                CodeBox(text: $text, isEditable: false)
                    .padding([.horizontal, .bottom], 12)
            }
        }
    }
}

struct TunnelExplanation: View {
    @EnvironmentObject private var model: AppModel
    let transaction: Transaction

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if case .tunnel(.certificateNotTrusted) = transaction.state {
                    Label("This connection wasn't decrypted", systemImage: "lock.trianglebadge.exclamationmark")
                        .font(.headline)
                    Text("The app on your device refused the HTTP Debugger certificate for \(transaction.host), so its traffic passed through untouched. HTTP Debugger only works once your app trusts the certificate.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Try decrypting again") { model.retryUntrustedHosts() }
                            .buttonStyle(.borderedProminent)
                        Button("Open Android setup") { model.sidebarSelection = .androidEmulator }
                    }
                    AndroidConfigCard(port: model.port)
                } else {
                    Label("Passed through without decrypting", systemImage: "lock")
                        .font(.headline)
                    Text("\(transaction.host) is a system service that rejects inspection, so HTTP Debugger leaves it alone.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)
        }
    }
}

/// Messages sent and received on a WebSocket.
struct WebSocketMessagesView: View {
    let messages: [WebSocketMessage]

    var body: some View {
        if messages.isEmpty {
            ContentUnavailableView("No messages yet", systemImage: "bubble.left.and.bubble.right",
                                   description: Text("Messages your app sends and receives on this WebSocket show up here."))
        } else {
            List(messages) { message in
                WebSocketMessageRow(message: message)
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
        }
    }
}

struct WebSocketMessageRow: View {
    let message: WebSocketMessage
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: message.direction == .sent ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                .foregroundStyle(message.direction == .sent ? Color.blue : Color.green)
                .help(message.direction == .sent ? "Sent by your app" : "Received from the server")
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(message.kind == .text ? .primary : .secondary)
                    .lineLimit(6)
                    .textSelection(.enabled)
                Text("\(Self.timeFormatter.string(from: message.at)) · \(ByteCountFormatter.string(fromByteCount: Int64(message.size), countStyle: .file))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Copy") { Clipboard.copy(text) }
        }
    }

    private var text: String {
        switch message.kind {
        case .text:
            let body = String(decoding: message.payload, as: UTF8.self)
            return message.size > message.payload.count ? body + " …" : body
        case .binary:
            return "Binary message"
        case .close:
            guard message.payload.count >= 2 else { return "Connection closed" }
            let code = Int(message.payload[message.payload.startIndex]) << 8 | Int(message.payload[message.payload.startIndex + 1])
            let reason = String(decoding: message.payload.dropFirst(2), as: UTF8.self)
            return "Connection closed (\(code))" + (reason.isEmpty ? "" : ": \(reason)")
        }
    }
}
