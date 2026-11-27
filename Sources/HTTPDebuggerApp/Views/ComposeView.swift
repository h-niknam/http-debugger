import HTTPDebuggerCore
import SwiftUI

/// Edit and Repeat: change a captured request and send it again.
struct ComposeView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ComposeDraft
    @State private var error: String?

    init(draft: ComposeDraft) {
        _draft = State(initialValue: draft)
    }

    private var methods: [String] {
        let common = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
        return common.contains(draft.method) ? common : common + [draft.method]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Edit and Repeat").font(.title2).fontWeight(.semibold)
                Text("Change anything, then send it. Your rules apply, and the result shows up in Traffic.")
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Picker("", selection: $draft.method) {
                    ForEach(methods, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .frame(width: 110)
                TextField("https://api.myapp.com/v1/users", text: $draft.url)
                    .font(.system(.body, design: .monospaced))
            }
            Text("Headers").fontWeight(.medium)
            CodeBox(text: $draft.headersText).frame(height: 120)
            if let binary = draft.binaryBody {
                Text("Body").fontWeight(.medium)
                Text("Binary body (\(ByteCountFormatter.string(fromByteCount: Int64(binary.count), countStyle: .file))). It's sent unchanged.")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                BodyEditor(text: $draft.body).frame(minHeight: 200)
            }
            HStack {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Send") {
                    if let message = model.send(draft) {
                        error = message
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .help("Send the request (⌘↩)")
            }
        }
        .padding(22)
        .frame(minWidth: 740, idealWidth: 840, minHeight: 560, idealHeight: 640)
        .onChange(of: draft.url) { error = nil }
    }
}
