import HTTPDebuggerCore
import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(selection: $model.sidebarSelection) {
                Section("Debug") {
                    Label("Traffic", systemImage: "list.bullet.rectangle.portrait")
                        .badge(model.transactions.count)
                        .tag(SidebarItem.traffic)
                    Label("Rules", systemImage: "checklist")
                        .badge(model.rules.filter(\.isEnabled).count)
                        .tag(SidebarItem.rules)
                }
                Section("Set up a device") {
                    Label("Android phone", systemImage: "smartphone").tag(SidebarItem.androidPhone)
                    Label("Android emulator", systemImage: "display").tag(SidebarItem.androidEmulator)
                    Label("iPhone or iPad", systemImage: "iphone.radiowaves.left.and.right").tag(SidebarItem.iPhone)
                    Label("iOS Simulator", systemImage: "iphone").tag(SidebarItem.simulator)
                    Label("This Mac", systemImage: "laptopcomputer").tag(SidebarItem.mac)
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
            .safeAreaInset(edge: .bottom) {
                ProxyStatusFooter()
            }
        } detail: {
            switch model.sidebarSelection ?? .traffic {
            case .traffic: TrafficView()
            case .rules: RulesView()
            case .androidPhone: AndroidSetupView(kind: .phone)
            case .androidEmulator: AndroidSetupView(kind: .emulator)
            case .iPhone: IPhoneSetupView()
            case .simulator: SimulatorSetupView()
            case .mac: MacSetupView()
            }
        }
        .sheet(item: $model.editorDraft) { draft in
            RuleEditorView(draft: draft)
                .environmentObject(model)
        }
        .sheet(item: $model.composeDraft) { draft in
            ComposeView(draft: draft)
                .environmentObject(model)
        }
        .sheet(item: Binding(get: { model.breakpointQueue.first }, set: { _ in })) { pause in
            BreakpointView(pause: pause)
                .environmentObject(model)
        }
        .alert("HTTP Debugger", isPresented: Binding(get: { model.alertMessage != nil }, set: { if !$0 { model.alertMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.alertMessage ?? "")
        }
    }
}

struct ProxyStatusFooter: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.caption).fontWeight(.medium)
                Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            SettingsLink {
                Image(systemName: model.decryptOnlyEnabled && !model.decryptOnlyHosts.isEmpty ? "gearshape.fill" : "gearshape")
            }
            .buttonStyle(.borderless)
            .help(model.decryptOnlyEnabled && !model.decryptOnlyHosts.isEmpty
                  ? "Settings (⌘,). Only some hosts are decrypted."
                  : "Settings (⌘,)")
            Button {
                Task { model.isRunning ? await model.stopProxy() : await model.startProxy() }
            } label: {
                Image(systemName: model.isRunning ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.borderless)
            .help(model.isRunning ? "Stop the proxy" : "Start the proxy")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var color: Color {
        switch model.status {
        case .running: return .green
        case .starting: return .orange
        case .stopped: return .gray
        case .failed: return .red
        }
    }

    private var title: String {
        switch model.status {
        case .running:
            let only = model.decryptOnlyHosts.count
            return model.decryptOnlyEnabled && only > 0 ? "Capturing \(only) host\(only == 1 ? "" : "s") only" : "Capturing"
        case .starting: return "Starting…"
        case .stopped: return "Paused"
        case .failed: return "Couldn't start"
        }
    }

    private var subtitle: String {
        switch model.status {
        case .running(let port):
            return model.allowNetworkDevices ? "\(model.lanAddress ?? "0.0.0.0"):\(port)" : "127.0.0.1:\(port)"
        case .failed(let message): return message
        default: return " "
        }
    }
}
