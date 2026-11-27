import AppKit
import HTTPDebuggerCore
import SwiftUI

struct RulesView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            if model.rules.isEmpty {
                ContentUnavailableView {
                    Label("No rules yet", systemImage: "checklist")
                } description: {
                    Text("Right-click any request in Traffic to Map Local it, send it to another server, change it, pause it or block it.")
                } actions: {
                    Button("Go to Traffic") { model.sidebarSelection = .traffic }
                    NewRuleMenu()
                }
            } else {
                List {
                    ForEach(model.rules) { rule in
                        RuleRow(rule: rule)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            }
        }
        .navigationTitle("Rules")
        .toolbar {
            ToolbarItemGroup {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([AppPaths.rulesFile])
                } label: {
                    Label("Show file", systemImage: "folder")
                }
                .help("Rules are saved as a JSON file you can back up or share")
                NewRuleMenu()
            }
        }
    }
}

/// "New rule" with a choice of kind.
struct NewRuleMenu: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Menu {
            ForEach(RuleKind.allCases) { kind in
                Button {
                    model.beginNewRule(kind)
                } label: {
                    Label(kind.title, systemImage: kind.icon)
                }
            }
        } label: {
            Label("New rule", systemImage: "plus")
        }
        .fixedSize()
    }
}

struct RuleRow: View {
    @EnvironmentObject private var model: AppModel
    let rule: ProxyRule

    var body: some View {
        HStack(spacing: 12) {
            Toggle("", isOn: Binding(get: { rule.isEnabled }, set: { model.setRule(rule.id, enabled: $0) }))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
            Image(systemName: rule.kind.icon)
                .foregroundStyle(rule.kind.color)
                .frame(width: 20)
                .help(rule.kind.title)
            VStack(alignment: .leading, spacing: 3) {
                Text(rule.name).fontWeight(.medium)
                HStack(spacing: 6) {
                    Text(rule.method ?? "ANY")
                        .font(.system(.caption, design: .monospaced).weight(.bold))
                        .foregroundStyle(.secondary)
                    Text(rule.urlPattern)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer()
            Text(summary)
                .font(.system(.callout, design: .monospaced).weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 260, alignment: .trailing)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(rule.kind.color.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 5))
            Menu {
                Button("Edit…") { model.beginEditing(rule) }
                Button("Duplicate") { model.duplicateRule(rule) }
                Divider()
                Button("Delete", role: .destructive) { model.deleteRule(rule.id) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.vertical, 6)
        .opacity(rule.isEnabled ? 1 : 0.55)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.beginEditing(rule) }
    }

    private var summary: String {
        switch rule.kind {
        case .mapLocal: return "\(rule.statusCode)"
        case .mapRemote: return "→ \(rule.destination)"
        case .rewrite: return rule.rewrites.count == 1 ? "1 change" : "\(rule.rewrites.count) changes"
        case .breakpoint:
            if rule.pauseRequest && rule.pauseResponse { return "Request + response" }
            return rule.pauseRequest ? "Request" : "Response"
        case .block: return "Blocked"
        }
    }
}
