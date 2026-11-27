import Foundation

enum AppPaths {
    static var support: URL {
        #if DEBUG
        if let dir = ProcessInfo.processInfo.environment["HTTPDEBUGGER_SUPPORT_DIR"] {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        #endif
        return base.appendingPathComponent("HTTPDebugger", isDirectory: true)
    }

    private static var base: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// The app used to be called Map Local. Moves its folder once, so rules and the certificate
    /// that devices already trust carry over.
    static func moveDataFromOldName() {
        let files = FileManager.default
        let old = base.appendingPathComponent("MapLocal", isDirectory: true)
        let new = base.appendingPathComponent("HTTPDebugger", isDirectory: true)
        guard support == new, files.fileExists(atPath: old.path), !files.fileExists(atPath: new.path) else { return }
        guard (try? files.moveItem(at: old, to: new)) != nil else { return }
        let certificates = new.appendingPathComponent("Certificate", isDirectory: true)
        for ext in ["pem", "key", "crt"] {
            let from = certificates.appendingPathComponent("MapLocal-CA.\(ext)")
            let to = certificates.appendingPathComponent("HTTPDebugger-CA.\(ext)")
            if files.fileExists(atPath: from.path), !files.fileExists(atPath: to.path) {
                try? files.moveItem(at: from, to: to)
            }
        }
    }

    static var rulesFile: URL { support.appendingPathComponent("rules.json") }
    static var certificateDirectory: URL { support.appendingPathComponent("Certificate", isDirectory: true) }
    static var certificatePEM: URL { certificateDirectory.appendingPathComponent("HTTPDebugger-CA.pem") }
    static var certificateDER: URL { certificateDirectory.appendingPathComponent("HTTPDebugger-CA.crt") }
}

/// Trusts the HTTP Debugger certificate on this Mac (needed only to capture the Mac's own traffic).
final class MacCertificateService: @unchecked Sendable {
    private let security = "/usr/bin/security"

    func isTrusted(pemPath: String) async -> Bool {
        let result = await Shell.run(security, ["verify-cert", "-c", pemPath], timeout: 15)
        return result.ok
    }

    /// macOS shows its own password / Touch ID prompt for this.
    func installAndTrust(pemPath: String) async -> ShellResult {
        let keychain = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Keychains/login.keychain-db"
        return await Shell.run(security, ["add-trusted-cert", "-r", "trustRoot", "-k", keychain, pemPath], timeout: 120)
    }

    func remove(pemPath: String, commonName: String) async -> ShellResult {
        let untrust = await Shell.run(security, ["remove-trusted-cert", pemPath], timeout: 120)
        _ = await Shell.run(security, ["delete-certificate", "-c", commonName], timeout: 30)
        return untrust
    }
}

/// Turns the Mac's HTTP/HTTPS proxy on and off. iOS Simulators use the Mac's network,
/// so this is how their traffic reaches HTTP Debugger. The previous settings are saved and
/// restored, even after a crash.
final class SystemProxyService: @unchecked Sendable {
    struct SavedProxy: Codable {
        var service: String
        var webEnabled: Bool
        var webServer: String
        var webPort: Int
        var secureEnabled: Bool
        var secureServer: String
        var securePort: Int
    }

    private let networksetup = "/usr/sbin/networksetup"
    private let savedKey = "SystemProxyService.saved"

    var isEnabledByUs: Bool {
        UserDefaults.standard.data(forKey: savedKey) != nil
    }

    private var saved: [SavedProxy] {
        get {
            guard let data = UserDefaults.standard.data(forKey: savedKey) else { return [] }
            return (try? JSONDecoder().decode([SavedProxy].self, from: data)) ?? []
        }
        set {
            if newValue.isEmpty {
                UserDefaults.standard.removeObject(forKey: savedKey)
            } else {
                UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: savedKey)
            }
        }
    }

    func activeServices() async -> [String] {
        let result = await Shell.run(networksetup, ["-listallnetworkservices"], timeout: 10)
        return result.output.split(whereSeparator: \.isNewline).dropFirst()
            .map(String.init)
            .filter { !$0.hasPrefix("*") && !$0.isEmpty }
    }

    private func readProxy(_ kind: String, service: String) async -> (Bool, String, Int) {
        let result = await Shell.run(networksetup, [kind, service], timeout: 10)
        var enabled = false, server = "", port = 0
        for line in result.output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "Enabled": enabled = parts[1] == "Yes"
            case "Server": server = parts[1]
            case "Port": port = Int(parts[1]) ?? 0
            default: break
            }
        }
        return (enabled, server, port)
    }

    /// Returns an error message, or nil on success.
    func enable(port: Int) async -> String? {
        let services = await activeServices()
        guard !services.isEmpty else { return "No network services found." }
        if !isEnabledByUs {
            var snapshot: [SavedProxy] = []
            for service in services {
                let web = await readProxy("-getwebproxy", service: service)
                let secure = await readProxy("-getsecurewebproxy", service: service)
                snapshot.append(SavedProxy(service: service, webEnabled: web.0, webServer: web.1, webPort: web.2,
                                           secureEnabled: secure.0, secureServer: secure.1, securePort: secure.2))
            }
            saved = snapshot
        }
        var commands: [[String]] = []
        for service in services {
            commands.append([networksetup, "-setwebproxy", service, "127.0.0.1", "\(port)"])
            commands.append([networksetup, "-setsecurewebproxy", service, "127.0.0.1", "\(port)"])
        }
        return await runAll(commands)
    }

    func disable() async -> String? {
        let commands = restoreCommands()
        guard !commands.isEmpty else { return nil }
        let error = await runAll(commands)
        if error == nil { saved = [] }
        return error
    }

    /// Blocking version for app quit.
    func disableSync() {
        let commands = restoreCommands()
        guard !commands.isEmpty else { return }
        var failed = false
        for command in commands {
            if !Shell.runSync(command[0], Array(command.dropFirst()), timeout: 5).ok { failed = true }
        }
        if !failed { saved = [] }
    }

    private func restoreCommands() -> [[String]] {
        var commands: [[String]] = []
        for entry in saved {
            if entry.webEnabled, !entry.webServer.isEmpty {
                commands.append([networksetup, "-setwebproxy", entry.service, entry.webServer, "\(entry.webPort)"])
            } else {
                commands.append([networksetup, "-setwebproxystate", entry.service, "off"])
            }
            if entry.secureEnabled, !entry.secureServer.isEmpty {
                commands.append([networksetup, "-setsecurewebproxy", entry.service, entry.secureServer, "\(entry.securePort)"])
            } else {
                commands.append([networksetup, "-setsecurewebproxystate", entry.service, "off"])
            }
        }
        return commands
    }

    /// Tries without a password first; asks for one only if macOS requires it.
    private func runAll(_ commands: [[String]]) async -> String? {
        var needsAdmin = false
        for command in commands {
            let result = await Shell.run(command[0], Array(command.dropFirst()), timeout: 10)
            if !result.ok {
                needsAdmin = true
                break
            }
        }
        guard needsAdmin else { return nil }
        let result = await Shell.runWithAdministratorPrivileges(commands)
        return result.ok ? nil : (result.combined.isEmpty ? "Couldn't change the Mac's proxy settings." : result.combined)
    }
}

enum Snippets {
    static let networkSecurityConfig = """
    <?xml version="1.0" encoding="utf-8"?>
    <!-- app/src/main/res/xml/network_security_config.xml -->
    <network-security-config>
        <!-- Only applies to debug builds. Release builds are unchanged. -->
        <debug-overrides>
            <trust-anchors>
                <certificates src="user" />
                <certificates src="system" />
            </trust-anchors>
        </debug-overrides>
    </network-security-config>
    """

    static let manifestAttribute = """
    <!-- AndroidManifest.xml -->
    <application
        android:networkSecurityConfig="@xml/network_security_config"
        ... >
    """

    static func flutter(port: Int) -> String {
        """
        // Flutter ignores the phone's proxy setting. In debug builds, add to main():
        import 'dart:io';

        class HttpDebuggerProxy extends HttpOverrides {
          @override
          HttpClient createHttpClient(SecurityContext? context) {
            return super.createHttpClient(context)
              ..findProxy = (uri) => 'PROXY 127.0.0.1:\(port);'
              ..badCertificateCallback = (cert, host, port) => true; // debug only
          }
        }

        void main() {
          assert(() { HttpOverrides.global = HttpDebuggerProxy(); return true; }());
          runApp(const MyApp());
        }
        """
    }
}
