import Foundation

struct IOSSimulator: Identifiable, Hashable, Sendable {
    let udid: String
    let name: String
    let runtime: String
    let isBooted: Bool

    var id: String { udid }
}

/// Uses `xcrun simctl` to manage iOS Simulators.
final class SimulatorService: @unchecked Sendable {
    private let xcrun = "/usr/bin/xcrun"

    var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: xcrun)
    }

    /// Booted simulators first, then a few available iPhones to boot.
    func listSimulators() async -> [IOSSimulator] {
        let result = await Shell.run(xcrun, ["simctl", "list", "devices", "available", "-j"], timeout: 20)
        guard result.ok, let data = result.output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let devices = json["devices"] as? [String: [[String: Any]]]
        else { return [] }

        var all: [IOSSimulator] = []
        for (runtimeID, list) in devices {
            guard runtimeID.contains("iOS") else { continue }
            let runtime = Self.runtimeName(runtimeID)
            for entry in list {
                guard let udid = entry["udid"] as? String, let name = entry["name"] as? String else { continue }
                let state = entry["state"] as? String ?? ""
                all.append(IOSSimulator(udid: udid, name: name, runtime: runtime, isBooted: state == "Booted"))
            }
        }
        return all.sorted { lhs, rhs in
            if lhs.isBooted != rhs.isBooted { return lhs.isBooted }
            if lhs.runtime != rhs.runtime { return lhs.runtime.compare(rhs.runtime, options: .numeric) == .orderedDescending }
            return lhs.name < rhs.name
        }
    }

    static func runtimeName(_ id: String) -> String {
        // com.apple.CoreSimulator.SimRuntime.iOS-26-1 -> iOS 26.1
        guard let last = id.split(separator: ".").last else { return id }
        let parts = last.split(separator: "-")
        guard let platform = parts.first else { return String(last) }
        return platform + " " + parts.dropFirst().joined(separator: ".")
    }

    func boot(udid: String) async -> ShellResult {
        let result = await Shell.run(xcrun, ["simctl", "boot", udid], timeout: 120)
        _ = await Shell.run("/usr/bin/open", ["-a", "Simulator"], timeout: 10)
        return result
    }

    /// Installs and trusts the certificate inside the simulator, no taps needed.
    func installCertificate(udid: String, pemPath: String) async -> ShellResult {
        await Shell.run(xcrun, ["simctl", "keychain", udid, "add-root-cert", pemPath], timeout: 30)
    }

    func openURL(udid: String, url: String) async -> ShellResult {
        await Shell.run(xcrun, ["simctl", "openurl", udid, url], timeout: 20)
    }
}
