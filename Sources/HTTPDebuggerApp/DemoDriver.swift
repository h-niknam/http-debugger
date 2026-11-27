#if DEBUG
import AppKit
import CoreGraphics
import Foundation

/// Debug builds only: records the window and runs scripted steps, for making demo GIFs.
///
///   HTTPDEBUGGER_RECORD_DIR=/dir      saves the window (with any open sheet) as dir/ml-<ms>.png, 5 times a second
///   HTTPDEBUGGER_RECORD_PAUSED=1      waits for a "record on" command before saving frames
///   HTTPDEBUGGER_COMMANDS=/file       runs each line appended to the file (see `run(_:)`)
///   HTTPDEBUGGER_SUPPORT_DIR=/dir     uses this folder instead of Application Support (own rules and certificate)
///   HTTPDEBUGGER_DEVICE_NAME=name     the name in a newly made certificate, instead of this Mac's name
///   HTTPDEBUGGER_ONLY_SERIAL=serial   shows only this Android device
@MainActor
final class DemoDriver {
    static let editorCommand = Notification.Name("HTTPDebuggerDemoEditorCommand")
    private static var shared: DemoDriver?

    private weak var model: AppModel?
    private let recordDir: URL?
    private let commandsFile: URL?
    private var handledLines = 0
    private var timer: Timer?
    private var lastCapture = Date.distantPast
    /// "record on" / "record off". Starts on unless HTTPDEBUGGER_RECORD_PAUSED is set.
    private var isRecording = ProcessInfo.processInfo.environment["HTTPDEBUGGER_RECORD_PAUSED"] == nil
    private let encodeQueue = DispatchQueue(label: "HTTPDebugger.demo.encode")

    static func startIfRequested(model: AppModel) {
        let env = ProcessInfo.processInfo.environment
        guard shared == nil, env["HTTPDEBUGGER_RECORD_DIR"] != nil || env["HTTPDEBUGGER_COMMANDS"] != nil else { return }
        shared = DemoDriver(model: model, env: env)
    }

    private init(model: AppModel, env: [String: String]) {
        self.model = model
        recordDir = env["HTTPDEBUGGER_RECORD_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        commandsFile = env["HTTPDEBUGGER_COMMANDS"].map { URL(fileURLWithPath: $0) }
        if let recordDir {
            try? FileManager.default.createDirectory(at: recordDir, withIntermediateDirectories: true)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        if isRecording, recordDir != nil, Date().timeIntervalSince(lastCapture) >= 0.2 {
            lastCapture = Date()
            capture()
        }
        runNewCommands()
    }

    // MARK: Recording

    private func capture() {
        guard let recordDir,
              let main = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil && $0.frame.width >= 900 }),
              var image = Self.image(of: main) else { return }
        if let sheet = main.attachedSheet, let sheetImage = Self.image(of: sheet) {
            image = Self.composite(base: image, baseFrame: main.frame, sheet: sheetImage, sheetFrame: sheet.frame) ?? image
        }
        let url = recordDir.appendingPathComponent("ml-\(Int(Date().timeIntervalSince1970 * 1000)).png")
        let frame = image
        encodeQueue.async {
            try? NSBitmapImageRep(cgImage: frame).representation(using: .png, properties: [:])?.write(to: url)
        }
    }

    /// An app may always capture its own windows, so no Screen Recording permission is needed.
    private static func image(of window: NSWindow) -> CGImage? {
        CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming, .nominalResolution])
    }

    private static func composite(base: CGImage, baseFrame: NSRect, sheet: CGImage, sheetFrame: NSRect) -> CGImage? {
        let scale = CGFloat(base.width) / baseFrame.width
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: base.width, height: base.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
        context.setFillColor(CGColor(gray: 0, alpha: 0.12))
        context.fill(CGRect(x: 0, y: 0, width: base.width, height: base.height))
        let rect = CGRect(x: (sheetFrame.minX - baseFrame.minX) * scale, y: (sheetFrame.minY - baseFrame.minY) * scale,
                          width: CGFloat(sheet.width), height: CGFloat(sheet.height))
        context.draw(sheet, in: rect)
        return context.makeImage()
    }

    // MARK: Commands

    private func runNewCommands() {
        guard let commandsFile, let text = try? String(contentsOf: commandsFile, encoding: .utf8) else { return }
        // The last piece has no newline yet (or is empty): wait for it.
        let lines = Array(text.split(separator: "\n", omittingEmptySubsequences: false).dropLast())
        guard lines.count > handledLines else { return }
        for line in lines[handledLines...] { run(String(line)) }
        handledLines = lines.count
    }

    private func run(_ line: String) {
        guard let model else { return }
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let command = parts.first ?? ""
        let argument = parts.count > 1 ? parts[1] : ""
        switch command {
        case "sidebar":
            let items: [String: SidebarItem] = [
                "traffic": .traffic, "rules": .rules, "android-emulator": .androidEmulator,
                "android-phone": .androidPhone, "iphone": .iPhone, "simulator": .simulator, "mac": .mac,
            ]
            model.sidebarSelection = items[argument] ?? .traffic
        case "setup", "open-settings", "test-page":
            Task {
                await model.refreshAndroidDevices()
                guard let device = model.androidDevices.first(where: { $0.serial == argument }) else { return }
                switch command {
                case "setup": await model.setUpAndroid(device)
                case "open-settings": await model.openCertificateSettings(device)
                default: await model.openTestPage(device)
                }
            }
        case "select":
            model.selectedTransactionID = model.filteredTransactions.first { $0.url.absoluteString.contains(argument) }?.id
        case "maplocal":
            if let transaction = model.selectedTransaction { model.beginMapLocal(transaction) }
        case "record":
            isRecording = argument != "off"
        case "replace", "set", "save":
            NotificationCenter.default.post(name: Self.editorCommand, object: nil, userInfo: ["command": command, "argument": argument])
        case "activate":
            // Recorded windows look inactive (grey) unless the app is in front.
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first { $0.sheetParent == nil && $0.frame.width >= 900 }?.makeKeyAndOrderFront(nil)
        case "wifi":
            model.allowNetworkDevices = argument != "off"
        case "filter":
            model.filterText = argument
        case "search":
            model.searchText = argument
        case "clear":
            model.clearTraffic()
        case "quit":
            NSApp.terminate(nil)
        case "dump":
            // Prints split views and their panes, to find what makes a window too wide.
            for window in NSApp.windows where window.isVisible {
                print("window \(window.frame.size) content \(window.contentView?.fittingSize ?? .zero)")
                func walk(_ view: NSView, depth: Int) {
                    if let split = view as? NSSplitView {
                        print(String(repeating: "  ", count: depth) + "split vertical=\(split.isVertical) \(split.frame.size)")
                        for pane in split.arrangedSubviews {
                            print(String(repeating: "  ", count: depth + 1) + "pane \(pane.frame.size) fitting \(pane.fittingSize) \(type(of: pane))")
                            func inner(_ view: NSView, _ level: Int) {
                                guard level < 7 else { return }
                                for child in view.subviews where !(child is NSSplitView) {
                                    print(String(repeating: "  ", count: depth + 2 + level) + "\(type(of: child)) \(child.frame.size) fitting \(child.fittingSize)")
                                    inner(child, level + 1)
                                }
                            }
                            if split.arrangedSubviews.count == 2, split.frame.width > 900, pane === split.arrangedSubviews.first, depth > 5 { inner(pane, 0) }
                        }
                    }
                    for subview in view.subviews { walk(subview, depth: depth + 1) }
                }
                if let root = window.contentView?.superview { walk(root, depth: 0) }
            }
            fflush(stdout)
        default:
            break
        }
    }
}
#endif
