import Foundation

struct AndroidDevice: Identifiable, Hashable, Sendable {
    let serial: String
    let state: String
    let displayName: String
    let isEmulator: Bool
    let sdkLevel: Int?

    var id: String { serial }
    var isReady: Bool { state == "device" }

    var versionText: String {
        guard let sdkLevel else { return "" }
        let names: [Int: String] = [24: "7", 25: "7.1", 26: "8", 27: "8.1", 28: "9", 29: "10", 30: "11", 31: "12", 32: "12L", 33: "13", 34: "14", 35: "15", 36: "16"]
        if let name = names[sdkLevel] { return "Android \(name)" }
        return "API \(sdkLevel)"
    }
}

/// Talks to Android devices and emulators through adb (from Android Studio's SDK).
final class ADBService: @unchecked Sendable {
    static let remoteCertificatePath = "/sdcard/Download/HTTPDebugger-CA.crt"

    let path: String?

    init() {
        path = Self.findADB()
    }

    static func findADB() -> String? {
        let env = ProcessInfo.processInfo.environment
        var candidates: [String] = []
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let root = env[key] { candidates.append(root + "/platform-tools/adb") }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        candidates += [
            home + "/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "/opt/homebrew/share/android-commandlinetools/platform-tools/adb",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func adb(_ arguments: [String], timeout: TimeInterval = 20) async -> ShellResult {
        guard let path else { return ShellResult(status: -1, output: "", error: "adb not found") }
        return await Shell.run(path, arguments, timeout: timeout)
    }

    private var serverStarted = false
    /// Device names and Android versions don't change while connected; ask adb once.
    private var infoCache: [String: (name: String, sdk: Int?)] = [:]

    /// Starting the adb server spawns a daemon; do it with output detached so we never hang.
    private func ensureServer() async {
        guard let path, !serverStarted else { return }
        _ = await Shell.runDetachedOutput(path, ["start-server"], timeout: 20)
        serverStarted = true
    }

    func listDevices() async -> [AndroidDevice] {
        guard path != nil else { return [] }
        await ensureServer()
        let result = await adb(["devices", "-l"])
        guard result.ok else { return [] }
        var devices: [AndroidDevice] = []
        for line in result.output.split(whereSeparator: \.isNewline).dropFirst() {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2 else { continue }
            let serial = parts[0]
            let state = parts[1]
            let isEmulator = serial.hasPrefix("emulator-")
            var model = parts.first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)) } ?? serial
            model = model.replacingOccurrences(of: "_", with: " ")
            var name = model
            var sdk: Int?
            if state == "device", let cached = infoCache[serial] {
                name = cached.name
                sdk = cached.sdk
            } else if state == "device" {
                if isEmulator {
                    let avd = await adb(["-s", serial, "emu", "avd", "name"], timeout: 5)
                    if let first = avd.output.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !first.isEmpty, first != "OK" {
                        name = first.replacingOccurrences(of: "_", with: " ")
                    }
                }
                let sdkResult = await adb(["-s", serial, "shell", "getprop", "ro.build.version.sdk"], timeout: 5)
                sdk = Int(sdkResult.output.trimmingCharacters(in: .whitespacesAndNewlines))
                infoCache[serial] = (name, sdk)
            }
            devices.append(AndroidDevice(serial: serial, state: state, displayName: name, isEmulator: isEmulator, sdkLevel: sdk))
        }
        return devices
    }

    /// Routes the device's traffic through the Mac over USB/adb (no Wi-Fi or IP needed).
    func routeTraffic(serial: String, port: Int) async -> ShellResult {
        let reverse = await adb(["-s", serial, "reverse", "tcp:\(port)", "tcp:\(port)"])
        guard reverse.ok else { return reverse }
        return await adb(["-s", serial, "shell", "settings", "put", "global", "http_proxy", "127.0.0.1:\(port)"])
    }

    func currentProxy(serial: String) async -> String {
        let result = await adb(["-s", serial, "shell", "settings", "get", "global", "http_proxy"], timeout: 5)
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Copies the certificate to the device's Downloads folder.
    func pushCertificate(serial: String, localPath: String) async -> ShellResult {
        let push = await adb(["-s", serial, "push", localPath, Self.remoteCertificatePath], timeout: 30)
        guard push.ok else { return push }
        // Ask the media scanner to index it so the file picker shows it right away.
        _ = await adb(["-s", serial, "shell", "am", "broadcast", "-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE",
                       "-d", "file://" + Self.remoteCertificatePath], timeout: 5)
        return push
    }

    func openSettings(serial: String) async -> ShellResult {
        // The main Settings page: its search finds "CA certificate" on every brand of phone.
        await adb(["-s", serial, "shell", "am", "start", "-a", "android.settings.SETTINGS"], timeout: 10)
    }

    func openURL(serial: String, url: String) async -> ShellResult {
        await adb(["-s", serial, "shell", "am", "start", "-a", "android.intent.action.VIEW", "-d", url], timeout: 10)
    }

    /// Puts the device back to normal so its internet keeps working without the Mac.
    func removeSetup(serial: String, port: Int) async -> ShellResult {
        let proxy = await adb(["-s", serial, "shell", "settings", "put", "global", "http_proxy", ":0"])
        _ = await adb(["-s", serial, "reverse", "--remove", "tcp:\(port)"])
        return proxy
    }

    /// Same as `removeSetup`, but blocking: used while the app quits.
    func removeSetupSync(serial: String, port: Int) {
        guard let path else { return }
        _ = Shell.runSync(path, ["-s", serial, "shell", "settings", "put", "global", "http_proxy", ":0"], timeout: 5)
        _ = Shell.runSync(path, ["-s", serial, "reverse", "--remove", "tcp:\(port)"], timeout: 5)
    }
}
