import HTTPDebuggerCore
import SwiftUI

/// How each rule kind looks and is described in the app.
extension RuleKind: Identifiable {
    public var id: String { rawValue }

    var title: String {
        switch self {
        case .mapLocal: return "Map Local"
        case .mapRemote: return "Map Remote"
        case .rewrite: return "Rewrite"
        case .breakpoint: return "Breakpoint"
        case .block: return "Block"
        }
    }

    /// The short label shown next to requests a rule changed.
    var badge: String {
        switch self {
        case .mapLocal: return "MAPPED"
        case .mapRemote: return "REMOTE"
        case .rewrite: return "REWRITE"
        case .breakpoint: return "BREAKPOINT"
        case .block: return "BLOCKED"
        }
    }

    var icon: String {
        switch self {
        case .mapLocal: return "square.and.pencil"
        case .mapRemote: return "arrow.triangle.turn.up.right.diamond"
        case .rewrite: return "slider.horizontal.3"
        case .breakpoint: return "pause.circle"
        case .block: return "nosign"
        }
    }

    var color: Color {
        switch self {
        case .mapLocal: return .purple
        case .mapRemote: return .blue
        case .rewrite: return .teal
        case .breakpoint: return .orange
        case .block: return .red
        }
    }

    var subtitle: String {
        switch self {
        case .mapLocal: return "Matching requests get this response instead of the real one."
        case .mapRemote: return "Matching requests go to a different server, like staging or your laptop."
        case .rewrite: return "Change headers, the body or the status on the way through."
        case .breakpoint: return "Pause matching requests so you can edit them by hand."
        case .block: return "Matching requests fail as if there were no internet."
        }
    }
}

struct RuleBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .bold))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(color.opacity(0.18))
            .foregroundStyle(color)
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

/// A status code field with a menu of common codes.
struct StatusCodeField: View {
    @Binding var code: String
    static let common = [200, 201, 204, 301, 302, 304, 400, 401, 403, 404, 409, 422, 429, 500, 502, 503]

    var body: some View {
        HStack(spacing: 8) {
            TextField("200", text: $code)
                .font(.system(.body, design: .monospaced))
                .frame(width: 70)
            Menu("Common codes") {
                ForEach(Self.common, id: \.self) { value in
                    Button("\(value) \(HTTPURLResponse.localizedString(forStatusCode: value).capitalized)") {
                        code = String(value)
                    }
                }
            }
            .fixedSize()
        }
    }
}

/// "Valid JSON" / "Invalid JSON" next to a body editor.
struct JSONStatus: View {
    let text: String

    var body: some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            Text("Empty body").font(.callout).foregroundStyle(.secondary)
        } else if trimmed.first == "{" || trimmed.first == "[" {
            if BodyFormatter.isValidJSON(text) {
                Label("Valid JSON", systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
            } else {
                Label("Invalid JSON", systemImage: "exclamationmark.circle.fill").font(.callout).foregroundStyle(.orange)
            }
        }
    }
}

/// A body editor with a JSON check and a Format button.
struct BodyEditor: View {
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Body").fontWeight(.medium)
                Spacer()
                JSONStatus(text: text)
                Button("Format JSON") {
                    if let pretty = BodyFormatter.prettyJSON(text) { text = pretty }
                }
                .disabled(!BodyFormatter.isValidJSON(text))
            }
            CodeBox(text: $text)
        }
    }
}
