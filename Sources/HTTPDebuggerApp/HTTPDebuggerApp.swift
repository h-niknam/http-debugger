import AppKit
import SwiftUI

@main
struct HTTPDebuggerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("HTTP Debugger", id: "main") {
            RootView()
                .environmentObject(model)
                .frame(minWidth: 980, minHeight: 620)
                .onAppear {
                    appDelegate.model = model
                    #if DEBUG
                    DemoDriver.startIfRequested(model: model)
                    #endif
                }
        }
        .defaultSize(width: 1240, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Map Local rule") { model.beginNewRule() }
                    .keyboardShortcut("n")
                Button("New request…") { model.beginCompose(from: nil) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Divider()
                Button("Open HAR…") { model.importHAR() }
                    .keyboardShortcut("o")
                Button("Export HAR…") { model.exportHAR() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
            }
            CommandMenu("Traffic") {
                Button("Map Local selected request") {
                    if let transaction = model.selectedTransaction { model.beginMapLocal(transaction) }
                }
                .keyboardShortcut("m")
                .disabled(model.selectedTransaction == nil)
                Button("Repeat") {
                    if let transaction = model.selectedTransaction { model.repeatRequest(transaction) }
                }
                .keyboardShortcut("r")
                .disabled(model.selectedTransaction == nil || model.selectedTransaction?.isTunnel == true)
                Button("Edit and Repeat…") {
                    if let transaction = model.selectedTransaction { model.beginCompose(from: transaction) }
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(model.selectedTransaction == nil || model.selectedTransaction?.isTunnel == true)
                Divider()
                Button("Clear traffic") { model.clearTraffic() }
                    .keyboardShortcut("k")
            }
        }

        Settings {
            SettingsView()
                .environmentObject(model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        #if DEBUG
        snapshotForLayoutCheck()
        #endif
    }

    #if DEBUG
    /// Debug builds only: HTTPDEBUGGER_SNAPSHOT=/path.png saves the window as a picture after a few
    /// seconds and quits. Lets layout be checked without screen recording.
    private func snapshotForLayoutCheck() {
        guard let path = ProcessInfo.processInfo.environment["HTTPDEBUGGER_SNAPSHOT"] else { return }
        let delay = Double(ProcessInfo.processInfo.environment["HTTPDEBUGGER_SNAPSHOT_DELAY"] ?? "") ?? 6
        if let search = ProcessInfo.processInfo.environment["HTTPDEBUGGER_SNAPSHOT_SEARCH"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay - 1.5) { [weak self] in
                self?.model?.searchText = search
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            if let view = NSApp.windows.first(where: { $0.isVisible })?.contentView?.superview,
               let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: image)
                try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            NSApp.terminate(nil)
        }
    }
    #endif

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            model?.cleanUpBeforeQuit()
        }
    }
}
