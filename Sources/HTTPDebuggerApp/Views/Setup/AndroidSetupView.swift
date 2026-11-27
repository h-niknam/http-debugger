import HTTPDebuggerCore
import SwiftUI

struct AndroidSetupView: View {
    enum Kind { case phone, emulator }
    enum Connection: String, CaseIterable, Identifiable {
        case usb = "USB cable"
        case wifi = "Wi-Fi (scan QR)"
        var id: String { rawValue }
    }

    @EnvironmentObject private var model: AppModel
    let kind: Kind
    @State private var connection: Connection = .usb

    var body: some View {
        SetupPage(
            icon: kind == .phone ? "smartphone" : "display",
            title: kind == .phone ? "Android phone" : "Android emulator",
            subtitle: kind == .phone ? "Connect with a USB cable for one-click setup, or use Wi-Fi." : "HTTP Debugger finds running emulators and sets them up for you."
        ) {
            if kind == .phone {
                Picker("", selection: $connection) {
                    ForEach(Connection.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 360)
            }
            if kind == .phone, connection == .wifi {
                WiFiSetupSection()
            } else {
                ADBSetupSection(kind: kind)
            }
            AndroidConfigCard(port: model.port)
        }
        .navigationTitle(kind == .phone ? "Android phone" : "Android emulator")
    }
}

/// One-click setup over adb (USB phones and emulators).
struct ADBSetupSection: View {
    @EnvironmentObject private var model: AppModel
    let kind: AndroidSetupView.Kind

    private var devices: [AndroidDevice] {
        model.androidDevices.filter { kind == .emulator ? $0.isEmulator : !$0.isEmulator }
    }

    var body: some View {
        Group {
            if model.adb.path == nil {
                Card(title: "Android tools not found") {
                    Text("HTTP Debugger uses adb from Android Studio. Install Android Studio (or the platform tools), then come back here.")
                        .foregroundStyle(.secondary)
                    CopyField(text: "brew install --cask android-platform-tools")
                }
            } else if devices.isEmpty {
                Card {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(kind == .emulator ? "Looking for running emulators…" : "Looking for a phone…").fontWeight(.medium)
                            Text(kind == .emulator
                                 ? "Start an emulator from Android Studio's Device Manager. It appears here by itself."
                                 : "Plug in your phone and turn on USB debugging (Settings → Developer options). Accept the “Allow USB debugging” prompt on the phone.")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            } else {
                ForEach(devices) { device in
                    AndroidDeviceCard(device: device)
                }
            }
        }
        .task {
            while !Task.isCancelled {
                await model.refreshAndroidDevices()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }
}

struct AndroidDeviceCard: View {
    @EnvironmentObject private var model: AppModel
    let device: AndroidDevice

    private var state: AndroidSetupState? { model.androidSetup[device.serial] }

    var body: some View {
        Card {
            HStack(spacing: 12) {
                Image(systemName: device.isEmulator ? "display" : "smartphone")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.displayName).font(.headline)
                    Text([device.versionText, device.serial].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !device.isReady {
                    Text(device.state == "unauthorized" ? "Accept the USB debugging prompt on the phone" : "Not ready (\(device.state))")
                        .foregroundStyle(.orange)
                } else if state == nil {
                    Button("Set up") {
                        Task { await model.setUpAndroid(device) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else {
                    Menu("Done") {
                        Button("Set up again") { Task { await model.setUpAndroid(device) } }
                        Button("Remove setup (restore normal internet)") { Task { await model.removeAndroidSetup(device) } }
                    }
                    .fixedSize()
                }
            }

            if let state {
                Divider().padding(.vertical, 4)
                checklist(state)
            }
        }
    }

    @ViewBuilder
    private func checklist(_ state: AndroidSetupState) -> some View {
        let verified = model.isLoopbackVerified(since: state.startedAt)
        VStack(alignment: .leading, spacing: 0) {
            ChecklistRow(
                status: state.isWorking ? .working : (state.trafficRouted ? .done : .failed),
                title: "Traffic goes through your Mac",
                detail: state.trafficRouted ? "Over adb. No Wi-Fi settings needed. Undone automatically when you quit." : state.error
            )
            ChecklistRow(
                status: state.isWorking ? .working : (state.certificatePushed ? .done : .failed),
                title: "Certificate copied to the device",
                detail: state.certificatePushed ? "Saved as HTTPDebugger-CA.crt in Downloads." : nil
            )
            ChecklistRow(
                status: verified ? .done : (state.settingsOpened ? .waiting : .todo),
                title: "Install the certificate (one time)",
                detail: verified ? "Installed and trusted." : "On the device: in Settings, search “CA certificate”, tap it, choose Install anyway, then pick HTTPDebugger-CA.crt."
            ) {
                if !verified {
                    Button("Open Settings on device") { Task { await model.openCertificateSettings(device) } }
                }
            }
            ChecklistRow(
                status: verified ? .done : .todo,
                title: "Check that HTTPS works",
                detail: verified ? "Verified: the device trusts HTTP Debugger." : "Opens a test page on the device. This turns green by itself."
            ) {
                if !verified {
                    Button("Open test page") { Task { await model.openTestPage(device) } }
                }
            }
            ChecklistRow(
                status: .todo,
                title: "Run your debug build",
                detail: "Add the network config below once, then your app's requests appear in Traffic."
            ) {
                Button("Go to Traffic") { model.sidebarSelection = .traffic }
            }
        }
    }
}

/// Wi-Fi setup: a QR code opens the setup page served by the proxy.
struct WiFiSetupSection: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Card(title: "Allow devices on Wi-Fi") {
            Toggle(isOn: $model.allowNetworkDevices) {
                Text("Let phones on this Wi-Fi network use HTTP Debugger. New devices need your approval.")
            }
            .toggleStyle(.switch)
        }
        if model.allowNetworkDevices, let setupURL = model.setupURL(os: "android"), let ip = model.lanAddress {
            Card {
                HStack(alignment: .top, spacing: 22) {
                    QRCodeView(text: setupURL, size: 150)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Scan with the phone's camera").font(.headline)
                        Text("It opens a setup page that downloads the certificate and shows each step. The phone must be on the same Wi-Fi as this Mac.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Then set the Wi-Fi proxy on the phone to Manual:").foregroundStyle(.secondary)
                        HStack(spacing: 14) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Hostname").font(.caption).foregroundStyle(.secondary)
                                CopyField(text: ip)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Port").font(.caption).foregroundStyle(.secondary)
                                CopyField(text: "\(model.port)")
                            }
                        }
                    }
                }
            }
            Card(title: "Progress") {
                let remoteVisitors = model.setupPageVisitors.filter { !NetworkInterfaces.isLoopback($0) }
                let remoteDownloads = model.certificateDownloaders.filter { !NetworkInterfaces.isLoopback($0) }
                let remoteVerified = model.verifiedClients.keys.filter { !NetworkInterfaces.isLoopback($0) }
                ChecklistRow(status: remoteVisitors.isEmpty ? .waiting : .done,
                             title: "Setup page opened",
                             detail: remoteVisitors.isEmpty ? "Waiting for the QR scan…" : "Opened by \(remoteVisitors.sorted().joined(separator: ", "))")
                ChecklistRow(status: remoteDownloads.isEmpty ? .todo : .done,
                             title: "Certificate downloaded",
                             detail: "Then install it: Settings → search “CA certificate” → Install anyway.")
                ForEach(model.pendingDevices, id: \.self) { client in
                    ChecklistRow(status: .waiting, title: "Allow \(client)?", detail: "This device wants to send its traffic through HTTP Debugger.") {
                        HStack {
                            Button("Deny") { model.deny(client) }
                            Button("Allow") { model.approve(client) }.buttonStyle(.borderedProminent)
                        }
                    }
                }
                if !model.approvedDevices.isEmpty {
                    ChecklistRow(status: .done, title: "Device allowed", detail: model.approvedDevices.joined(separator: ", "))
                }
                ChecklistRow(status: remoteVerified.isEmpty ? .todo : .done,
                             title: "HTTPS works",
                             detail: remoteVerified.isEmpty ? "Tap “Test HTTPS” on the setup page. This turns green by itself." : "Verified on \(remoteVerified.sorted().joined(separator: ", ")).")
            }
            Label("When you're done, set the phone's Wi-Fi proxy back to None. HTTP Debugger can't undo Wi-Fi settings for you.", systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if model.allowNetworkDevices {
            Card {
                Text("This Mac isn't connected to a network. Connect to Wi-Fi and try again.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
