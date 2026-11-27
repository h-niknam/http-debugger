import Foundation

struct ShellResult: Sendable {
    let status: Int32
    let output: String
    let error: String

    var ok: Bool { status == 0 }
    var combined: String {
        [output, error].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

/// Runs command-line tools (adb, xcrun, security, networksetup) off the main thread.
enum Shell {
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 30) async -> ShellResult {
        await Task.detached(priority: .userInitiated) {
            runSync(executable, arguments, timeout: timeout)
        }.value
    }

    /// Runs a tool and ignores its output. Use for commands that may leave a
    /// background daemon holding the output pipes open (like `adb start-server`).
    static func runDetachedOutput(_ executable: String, _ arguments: [String], timeout: TimeInterval = 30) async -> Int32 {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do { try process.run() } catch { return -1 }
            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning, Date() < deadline { usleep(50_000) }
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            return process.terminationStatus
        }.value
    }

    static func runSync(_ executable: String, _ arguments: [String], timeout: TimeInterval = 30) -> ShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            return ShellResult(status: -1, output: "", error: error.localizedDescription)
        }
        let box = OutputBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            box.setOutput(outPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            box.setError(errPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        process.waitUntilExit()
        timer.cancel()
        _ = group.wait(timeout: .now() + 2)
        return ShellResult(
            status: process.terminationStatus,
            output: String(decoding: box.output, as: UTF8.self),
            error: String(decoding: box.error, as: UTF8.self)
        )
    }

    /// Runs shell commands with an administrator password prompt (Touch ID where available).
    static func runWithAdministratorPrivileges(_ commands: [[String]]) async -> ShellResult {
        let script = commands.map { $0.map(quote).joined(separator: " ") }.joined(separator: " && ")
        let escaped = script.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"\(escaped)\" with administrator privileges"
        return await run("/usr/bin/osascript", ["-e", appleScript], timeout: 120)
    }

    static func quote(_ argument: String) -> String {
        if argument.range(of: "^[A-Za-z0-9_@%+=:,./-]+$", options: .regularExpression) != nil {
            return argument
        }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var output = Data()
    private(set) var error = Data()

    func setOutput(_ data: Data) { lock.lock(); output = data; lock.unlock() }
    func setError(_ data: Data) { lock.lock(); error = data; lock.unlock() }
}
