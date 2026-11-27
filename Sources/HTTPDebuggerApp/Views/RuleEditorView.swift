import HTTPDebuggerCore
import SwiftUI

/// Create or edit any rule. Opens prefilled from the request it was made from.
struct RuleEditorView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: RuleDraft
    @State private var error: String?

    private let methods = ["", "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    init(draft: RuleDraft) {
        _draft = State(initialValue: draft)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                Image(systemName: draft.kind.icon)
                    .font(.system(size: 22))
                    .foregroundStyle(draft.kind.color)
                    .frame(width: 36, height: 36)
                    .background(draft.kind.color.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(draft.isNew ? draft.kind.title : "Edit \(draft.kind.title) rule").font(.title2).fontWeight(.semibold)
                    Text(draft.kind.subtitle).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Enabled", isOn: $draft.isEnabled).toggleStyle(.switch)
            }
            .padding(.bottom, 14)

            if draft.isNew {
                Picker("", selection: $draft.kind) {
                    ForEach(RuleKind.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.bottom, 16)
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    Text("Name").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    TextField("Fake premium user", text: $draft.name)
                }
                GridRow {
                    Text("When").foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Picker("", selection: $draft.method) {
                            ForEach(methods, id: \.self) { Text($0.isEmpty ? "Any method" : $0).tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 130)
                        TextField("https://api.myapp.com/v1/users/*", text: $draft.urlPattern)
                            .font(.system(.body, design: .monospaced))
                    }
                }
                GridRow {
                    Color.clear.frame(width: 1, height: 1)
                    HStack(spacing: 16) {
                        Toggle("Match the query string too", isOn: $draft.matchQuery)
                        Text("Use * to match anything, like /users/*").font(.callout).foregroundStyle(.secondary)
                    }
                }
                kindRows
            }

            kindBody
                .padding(.top, 16)

            HStack {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                Spacer()
                if !draft.isNew {
                    Button("Delete rule", role: .destructive) {
                        model.deleteRule(draft.id)
                        dismiss()
                    }
                }
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save rule") {
                    if let message = model.save(draft) {
                        error = message
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut("s")
                .buttonStyle(.borderedProminent)
            }
            .padding(.top, 14)
        }
        .padding(22)
        .frame(minWidth: 780, idealWidth: 880, minHeight: 620, idealHeight: 720)
        .onChange(of: draft.urlPattern) { error = nil }
        .onChange(of: draft.kind) { error = nil }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: DemoDriver.editorCommand)) { note in
            demoCommand(note.userInfo?["command"] as? String ?? "", argument: note.userInfo?["argument"] as? String ?? "")
        }
        #endif
    }

    #if DEBUG
    /// Demo GIFs: "replace old|new" types the new text over the old one; "set a.b|value" types a new
    /// value for key b inside object a; "save" saves.
    private func demoCommand(_ command: String, argument: String) {
        switch command {
        case "replace", "set":
            let pieces = argument.components(separatedBy: "|")
            guard pieces.count == 2 else { return }
            var range: Range<String.Index>
            if command == "set" {
                var from = draft.body.startIndex
                var key: Range<String.Index>?
                for name in pieces[0].split(separator: ".") {
                    key = draft.body.range(of: "\"\(name)\": ", range: from..<draft.body.endIndex)
                    guard let found = key else { return }
                    from = found.upperBound
                }
                guard let key else { return }
                let end = draft.body[key.upperBound...].firstIndex(where: { $0 == "," || $0 == "\n" }) ?? draft.body.endIndex
                range = key.upperBound..<end
            } else {
                guard let found = draft.body.range(of: pieces[0]) else { return }
                range = found
            }
            let before = String(draft.body[..<range.lowerBound])
            let after = String(draft.body[range.upperBound...])
            let typed = pieces[1]
            Task { @MainActor in
                for count in 0...typed.count {
                    draft.body = before + String(typed.prefix(count)) + after
                    try? await Task.sleep(for: .milliseconds(55))
                }
            }
        case "save":
            if let message = model.save(draft) { error = message } else { dismiss() }
        default:
            break
        }
    }
    #endif

    // MARK: Fields for each kind

    @ViewBuilder private var kindRows: some View {
        switch draft.kind {
        case .mapLocal:
            GridRow {
                Text("Status").foregroundStyle(.secondary)
                StatusCodeField(code: $draft.statusCode)
            }
            GridRow(alignment: .top) {
                Text("Headers").foregroundStyle(.secondary).padding(.top, 6)
                CodeBox(text: $draft.headersText).frame(height: 72)
            }
        case .mapRemote:
            GridRow {
                Text("Send to").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    TextField("https://staging.myapp.com", text: $draft.destination)
                        .font(.system(.body, design: .monospaced))
                    Text("The path and query stay the same unless you add a path here. http://localhost:3000 works too.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        case .breakpoint:
            GridRow {
                Text("Pause").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("The request, before it goes to the server", isOn: $draft.pauseRequest)
                    Toggle("The response, before your app gets it", isOn: $draft.pauseResponse)
                }
            }
        case .rewrite, .block:
            EmptyView()
        }
    }

    @ViewBuilder private var kindBody: some View {
        switch draft.kind {
        case .mapLocal:
            BodyEditor(text: $draft.body).frame(minHeight: 240)
        case .mapRemote:
            mapRemotePreview
            Spacer(minLength: 0)
        case .rewrite:
            RewriteActionsEditor(actions: $draft.rewrites)
        case .breakpoint:
            Note(icon: "pause.circle", text: "When a request matches, HTTP Debugger comes to the front and shows it. Change anything, then press Continue. Abort makes the app see a network error.")
            Spacer(minLength: 0)
        case .block:
            Note(icon: "nosign", text: "Matching requests fail right away, as if the phone had no internet. Use it to test offline screens, retries and error messages.")
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private var mapRemotePreview: some View {
        let preview = ProxyRule(name: "", kind: .mapRemote, urlPattern: "*", destination: draft.destination)
        if let example = exampleURL, let result = preview.remoteURL(for: example) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Example").font(.caption).foregroundStyle(.secondary)
                Text(example.absoluteString).font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                Image(systemName: "arrow.down").foregroundStyle(.blue)
                Text(result.absoluteString).font(.system(.callout, design: .monospaced))
            }
            .textSelection(.enabled)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.blue.opacity(0.07))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    /// A real URL to preview Map Remote with: the request the rule came from, or the pattern.
    private var exampleURL: URL? {
        if let url = draft.exampleURL { return url }
        var pattern = draft.urlPattern.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "*", with: "x")
        if !pattern.contains("://") { pattern = "https://" + pattern }
        pattern = pattern.replacingOccurrences(of: "x://", with: "https://")
        return URL(string: pattern).flatMap { $0.host == nil ? nil : $0 }
    }
}

private struct Note: View {
    let icon: String
    let text: String

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: icon)
        }
        .foregroundStyle(.secondary)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

/// The list of changes a Rewrite rule makes.
struct RewriteActionsEditor: View {
    @Binding var actions: [RewriteAction]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Changes").fontWeight(.medium)
                Spacer()
                Button {
                    actions.append(RewriteAction(target: .response, kind: .setHeader))
                } label: {
                    Label("Add change", systemImage: "plus")
                }
            }
            ScrollView {
                VStack(spacing: 8) {
                    ForEach($actions) { $action in
                        RewriteActionRow(action: $action) {
                            actions.removeAll { $0.id == action.id }
                        }
                    }
                }
            }
            Text("Changes run from top to bottom. Text in the body is replaced everywhere it appears.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

struct RewriteActionRow: View {
    @Binding var action: RewriteAction
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Picker("", selection: $action.target) {
                Text("Request").tag(RewriteAction.Target.request)
                Text("Response").tag(RewriteAction.Target.response)
            }
            .labelsHidden()
            .frame(width: 110)
            .disabled(action.kind == .setStatus)
            Picker("", selection: $action.kind) {
                Text("Set header").tag(RewriteAction.Kind.setHeader)
                Text("Remove header").tag(RewriteAction.Kind.removeHeader)
                Text("Replace in body").tag(RewriteAction.Kind.replaceBody)
                Text("Set status").tag(RewriteAction.Kind.setStatus)
            }
            .labelsHidden()
            .frame(width: 150)
            Group {
                switch action.kind {
                case .setHeader:
                    TextField("Header name", text: $action.key)
                    TextField("Value", text: $action.value)
                case .removeHeader:
                    TextField("Header name", text: $action.key)
                case .replaceBody:
                    TextField("Find", text: $action.key)
                    TextField("Replace with", text: $action.value)
                case .setStatus:
                    TextField("404", text: $action.key).frame(width: 80)
                    Spacer()
                }
            }
            .font(.system(.body, design: .monospaced))
            Button(action: onDelete) {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Remove this change")
        }
        .onChange(of: action.kind) {
            if action.kind == .setStatus { action.target = .response }
        }
    }
}
