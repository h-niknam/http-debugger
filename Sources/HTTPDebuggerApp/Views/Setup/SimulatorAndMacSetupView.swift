import AppKit
import HTTPDebuggerCore
import SwiftUI

struct SimulatorSetupView: View {
    @EnvironmentObject private var model: AppModel
    @State private var testStartedAt = Date.distantFuture

    private var booted: [IOSSimulator] { model.simulators.filter(\.isBooted) }
    private var bootable: [IOSSimulator] {
        Array(model.simulators.filter { !$0.isBooted && $0.name.contains("iPhone") }.prefix(4))
    }

    var body: some View {
        SetupPage(icon: "iphone", title: "iOS Simulator", subtitle: "One click: HTTP Debugger installs and trusts the certificate inside the simulator.") {
            if !model.simulatorService.isAvailable {
                Card(title: "Xcode not found") {
                    Text("Install Xcode to use iOS Simulators.").foregroundStyle(.secondary)
                }
            } else if booted.isEmpty {
                Card(title: "No simulator is running") {
                    Text("Start one here or from Xcode. It appears here by itself.").foregroundStyle(.secondary)
                    ForEach(bootable) { simulator in
                        HStack {
                            Text(simulator.name)
                            Text(simulator.runtime).foregroundStyle(.secondary)
                            Spacer()
                            Button("Start") { Task { await model.boot(simulator) } }
                        }
                    }
                }
            } else {
                ForEach(booted) { simulator in
                    simulatorCard(simulator)
                }
            }

            if let message = model.simulatorMessage {
                Label(message, systemImage: "info.circle").foregroundStyle(.secondary)
            }

            Card(title: "How it works") {
                Text("Simulators use your Mac's network, so HTTP Debugger turns on the Mac's proxy while you debug and turns it off when you quit. Your Mac's own HTTPS traffic is only decrypted if you also trust the certificate on this Mac.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("Mac proxy on (needed for simulators)", isOn: Binding(
                    get: { model.systemProxyOn },
                    set: { value in Task { await model.setSystemProxy(value) } }
                ))
                .toggleStyle(.switch)
            }
        }
        .navigationTitle("iOS Simulator")
        .task {
            while !Task.isCancelled {
                await model.refreshSimulators()
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
    }

    @ViewBuilder
    private func simulatorCard(_ simulator: IOSSimulator) -> some View {
        let isSetUp = model.simulatorSetupDone.contains(simulator.udid)
        let verified = model.isLoopbackVerified(since: testStartedAt)
        Card {
            HStack(spacing: 12) {
                Image(systemName: "iphone").font(.title2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(simulator.name).font(.headline)
                    Text(simulator.runtime).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button(isSetUp ? "Set up again" : "Set up") {
                    Task { await model.setUpSimulator(simulator) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            if isSetUp {
                Divider().padding(.vertical, 4)
                ChecklistRow(status: .done, title: "Certificate installed and trusted", detail: "Done inside the simulator. No taps needed.")
                ChecklistRow(status: model.systemProxyOn ? .done : .failed, title: "Traffic goes through HTTP Debugger",
                             detail: model.systemProxyOn ? "Through the Mac's proxy." : "Turn on the Mac proxy below.")
                ChecklistRow(status: verified ? .done : .todo, title: "Check that HTTPS works",
                             detail: verified ? "Verified." : "Opens a test page in Safari on the simulator.") {
                    if !verified {
                        Button("Open test page") {
                            testStartedAt = Date()
                            Task { await model.openTestPage(simulator) }
                        }
                    }
                }
            }
        }
    }
}

struct MacSetupView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        SetupPage(icon: "laptopcomputer", title: "This Mac", subtitle: "Capture traffic from browsers and apps on this Mac.") {
            Card(title: "Trust the certificate") {
                HStack(spacing: 12) {
                    Image(systemName: model.macTrustsCertificate ? "checkmark.seal.fill" : "seal")
                        .font(.title)
                        .foregroundStyle(model.macTrustsCertificate ? .green : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.macTrustsCertificate ? "Trusted on this Mac" : "Not trusted yet").fontWeight(.medium)
                        Text("Needed only to decrypt this Mac's own HTTPS traffic. Android setup doesn't need it.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.macTrustsCertificate {
                        Button("Remove") { Task { await model.removeFromMac() } }
                    } else {
                        Button("Install and trust") { Task { await model.trustOnMac() } }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    }
                }
                Text("macOS asks for your password or Touch ID to confirm.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Card(title: "Capture this Mac's traffic") {
                Toggle("Send this Mac's traffic through HTTP Debugger", isOn: Binding(
                    get: { model.systemProxyOn },
                    set: { value in Task { await model.setSystemProxy(value) } }
                ))
                .toggleStyle(.switch)
                Text("Turns on the Mac's HTTP and HTTPS proxy. Your previous settings come back when you turn this off or quit.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let message = model.macMessage {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }

            Card(title: "Your certificate") {
                Text(model.authority.commonName).font(.system(.body, design: .monospaced))
                Text("Created on this Mac. Its private key never leaves this Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([AppPaths.certificatePEM])
                    }
                    Button("Copy certificate (PEM)") { Clipboard.copy(model.authority.certificatePEM) }
                }
            }

            Card(title: "Proxy address") {
                HStack(spacing: 14) {
                    CopyField(text: "127.0.0.1:\(model.port)")
                    if model.allowNetworkDevices, let ip = model.lanAddress {
                        CopyField(text: "\(ip):\(model.port)")
                    }
                }
                Text(verbatim: "Point any tool at this address, for example: curl -x http://127.0.0.1:\(model.port) https://example.com")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .navigationTitle("This Mac")
        .task { await model.refreshMacTrust() }
    }
}
