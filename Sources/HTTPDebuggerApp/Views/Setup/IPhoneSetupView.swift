import HTTPDebuggerCore
import SwiftUI

/// A real iPhone or iPad over Wi-Fi. Apple lets only the device itself change its proxy and trust
/// a certificate, so this is a guided checklist that ticks itself off as the device does each step.
struct IPhoneSetupView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        SetupPage(
            icon: "iphone.radiowaves.left.and.right",
            title: "iPhone or iPad",
            subtitle: "Over Wi-Fi. iPhones only allow these settings on the device itself, so it takes a few taps once."
        ) {
            Card(title: "Allow devices on Wi-Fi") {
                Toggle(isOn: $model.allowNetworkDevices) {
                    Text("Let devices on this Wi-Fi network use HTTP Debugger. New devices need your approval.")
                }
                .toggleStyle(.switch)
            }
            if model.allowNetworkDevices, let setupURL = model.setupURL(os: "ios"), let ip = model.lanAddress {
                Card {
                    HStack(alignment: .top, spacing: 22) {
                        QRCodeView(text: setupURL, size: 150)
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Scan with the iPhone's Camera").font(.headline)
                            Text("It opens a setup page in Safari with every step. The iPhone must be on the same Wi-Fi as this Mac.")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("You'll type these into the iPhone's Wi-Fi proxy:").foregroundStyle(.secondary)
                            HStack(spacing: 14) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Server").font(.caption).foregroundStyle(.secondary)
                                    CopyField(text: ip)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Port").font(.caption).foregroundStyle(.secondary)
                                    CopyField(text: String(model.port))
                                }
                            }
                        }
                    }
                }
                Card(title: "Progress") {
                    checklist(ip: ip)
                }
                Label("When you're done: on the iPhone, set Configure Proxy back to Off, and remove the profile in Settings → General → VPN & Device Management.", systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.allowNetworkDevices {
                Card {
                    Text("This Mac isn't connected to a network. Connect to Wi-Fi and try again.")
                        .foregroundStyle(.secondary)
                }
            }
            Card(title: "Your app") {
                Text("Nothing to change in your app: iPhone apps trust the certificate once it's fully trusted. Apps that pin their own certificates can't be decrypted.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .navigationTitle("iPhone or iPad")
    }

    @ViewBuilder
    private func checklist(ip: String) -> some View {
        let devices = model.appleClients
        let opened = !devices.isEmpty
        let downloaded = !model.certificateDownloaders.isDisjoint(with: devices)
        let verified = model.verifiedClients.keys.contains { devices.contains($0) }
        let approved = model.approvedDevices.contains { devices.contains($0) }
        let proxySet = verified || approved || model.pendingDevices.contains { devices.contains($0) }
        VStack(alignment: .leading, spacing: 0) {
            ChecklistRow(status: opened ? .done : .waiting,
                         title: "Setup page opened",
                         detail: opened ? "Opened on \(devices.sorted().joined(separator: ", "))." : "Waiting for the QR scan…")
            ChecklistRow(status: downloaded ? .done : .todo,
                         title: "Certificate downloaded",
                         detail: downloaded ? "Saved on the iPhone as a profile." : "On the page, tap Download certificate, then Allow.")
            ChecklistRow(status: verified ? .done : (downloaded ? .waiting : .todo),
                         title: "Certificate installed and trusted",
                         detail: verified
                             ? "Installed and trusted."
                             : "Settings → Profile Downloaded → Install. Then Settings → General → About → Certificate Trust Settings → turn it on.")
            ChecklistRow(status: proxySet ? .done : .todo,
                         title: "Wi-Fi proxy set",
                         detail: proxySet ? "The iPhone sends its traffic to this Mac." : "Settings → Wi-Fi → ⓘ → Configure Proxy → Manual. Server \(ip), port \(String(model.port)).")
            ForEach(model.pendingDevices, id: \.self) { client in
                ChecklistRow(status: .waiting, title: "Allow \(client)?", detail: "This device wants to send its traffic through HTTP Debugger.") {
                    HStack {
                        Button("Deny") { model.deny(client) }
                        Button("Allow") { model.approve(client) }.buttonStyle(.borderedProminent)
                    }
                }
            }
            ChecklistRow(status: verified ? .done : .todo,
                         title: "HTTPS works",
                         detail: verified ? "Verified. Open your app: its requests appear in Traffic." : "On the iPhone, tap Test HTTPS on the setup page. This turns green by itself.") {
                if verified {
                    Button("Go to Traffic") { model.sidebarSelection = .traffic }
                }
            }
        }
    }
}
