import HTTPDebuggerCore
import SwiftUI

/// Shown when a request or response hits a breakpoint. Edit it, then Continue or Abort.
struct BreakpointView: View {
    @EnvironmentObject private var model: AppModel
    let pause: BreakpointPause
    @State private var method: String
    @State private var url: String
    @State private var status: String
    @State private var headersText: String
    @State private var bodyText: String
    @State private var error: String?
    private let initialBodyText: String
    private let isBinary: Bool

    init(pause: BreakpointPause) {
        self.pause = pause
        _method = State(initialValue: pause.method)
        _url = State(initialValue: pause.url)
        _status = State(initialValue: String(pause.statusCode))
        _headersText = State(initialValue: HeaderText.format(pause.headers))
        let text = String(data: pause.body, encoding: .utf8)
        let shown = text.map { BodyFormatter.prettyJSON($0) ?? $0 } ?? ""
        _bodyText = State(initialValue: shown)
        initialBodyText = shown
        isBinary = text == nil && !pause.body.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(pause.stage == .request ? "Request paused" : "Response paused")
                        .font(.title2).fontWeight(.semibold)
                    Text(pause.stage == .request
                         ? "Your breakpoint “\(pause.ruleName)” stopped it before it reached the server. Edit anything, then press Continue."
                         : "Your breakpoint “\(pause.ruleName)” stopped it before your app got it. Edit anything, then press Continue.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if model.breakpointQueue.count > 1 {
                    Text("\(model.breakpointQueue.count - 1) more waiting")
                        .font(.callout)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.15))
                        .clipShape(Capsule())
                }
            }

            if pause.stage == .request {
                HStack(spacing: 8) {
                    TextField("GET", text: $method).frame(width: 90)
                    TextField("https://api.myapp.com/v1/users", text: $url)
                }
                .font(.system(.body, design: .monospaced))
            } else {
                HStack(spacing: 8) {
                    Text(pause.method).font(.system(.callout, design: .monospaced).weight(.bold))
                    Text(pause.url).font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                HStack(spacing: 8) {
                    Text("Status").foregroundStyle(.secondary)
                    StatusCodeField(code: $status)
                    Spacer()
                }
            }

            Text("Headers").fontWeight(.medium)
            CodeBox(text: $headersText).frame(height: 110)

            if isBinary {
                Text("Body").fontWeight(.medium)
                Text("Binary body (\(ByteCountFormatter.string(fromByteCount: Int64(pause.body.count), countStyle: .file))). It's sent unchanged.")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                BodyEditor(text: $bodyText).frame(minHeight: 200)
            }

            HStack {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                Spacer()
                Button("Abort", role: .destructive) {
                    model.resumeBreakpoint(pause, with: .abort)
                }
                .help("Fail the request: your app sees a network error")
                Button("Continue") { proceed() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .help("Send it on with your changes (⌘↩)")
            }
        }
        .padding(22)
        .frame(minWidth: 780, idealWidth: 880, minHeight: 600, idealHeight: 680)
        .interactiveDismissDisabled()
    }

    private func proceed() {
        var edited = pause
        switch HeaderText.parse(headersText) {
        case .success(let headers): edited.headers = headers
        case .failure(let parseError):
            error = parseError.message
            return
        }
        // Untouched text keeps the original bytes (pretty-printing isn't a change).
        edited.body = isBinary || bodyText == initialBodyText ? pause.body : Data(bodyText.utf8)
        if pause.stage == .request {
            guard let parsed = URL(string: url.trimmingCharacters(in: .whitespaces)), parsed.host != nil else {
                error = "Enter a full URL, like https://api.myapp.com/v1/users."
                return
            }
            edited.url = parsed.absoluteString
            edited.method = method.trimmingCharacters(in: .whitespaces).uppercased()
        } else {
            guard let code = Int(status.trimmingCharacters(in: .whitespaces)), (100...599).contains(code) else {
                error = "Status code must be a number from 100 to 599."
                return
            }
            edited.statusCode = code
        }
        model.resumeBreakpoint(pause, with: .proceed(edited))
    }
}
