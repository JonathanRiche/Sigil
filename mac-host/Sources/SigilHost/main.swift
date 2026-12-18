// Sigil Host.app: a menu-bar agent that owns the Screen Recording and
// Accessibility permissions and serves Gliff sessions to `gliff-server`.
import AppKit
import GliffProto

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let server = HostServer()
    private var statusItem: NSStatusItem?
    private var refreshTimer: Timer?
    private var serving = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        guard server.start() else {
            Log.info("another Sigil Host instance is running; exiting")
            NSApp.terminate(nil)
            return
        }
        serving = true
        Log.info("Sigil Host started pid \(getpid()) screenRecording=\(Permissions.screenRecording) accessibility=\(Permissions.accessibility)")
        Permissions.requestIfNeeded()
        // SIGIL_NO_STATUS_ITEM=1: no menu-bar icon (test runs started from a shell).
        if ProcessInfo.processInfo.environment["SIGIL_NO_STATUS_ITEM"] != "1" {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        }
        Hub.shared.onChange = { [weak self] in self?.refresh() }
        Hub.shared.watchDisplays()
        // Permission changes have no notification; re-check periodically.
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        refreshTimer = t
        refresh()
    }

    private func refresh() {
        guard let item = statusItem else { return }
        let screen = Permissions.screenRecording
        let ax = Permissions.accessibility
        let sessions = Hub.shared.all.count
        let symbol: String
        if !screen || !ax {
            symbol = "exclamationmark.triangle"
        } else if sessions > 0 {
            symbol = "display.and.arrow.down"
        } else {
            symbol = "display"
        }
        item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Sigil Host")
        item.button?.toolTip = sessions > 0 ? "Sigil: remote session active" : "Sigil Host"

        let menu = NSMenu()
        func info(_ title: String) {
            let m = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            m.isEnabled = false
            menu.addItem(m)
        }
        info(sessions > 0 ? "Remote session active" : "No remote session")
        menu.addItem(.separator())
        info("Screen Recording: " + (screen ? "allowed" : "not allowed"))
        info("Accessibility: " + (ax ? "allowed" : "not allowed"))
        if !screen {
            menu.addItem(withTitle: "Open Screen Recording Settings…", action: #selector(openScreenSettings), keyEquivalent: "")
                .target = self
        }
        if !ax {
            menu.addItem(withTitle: "Open Accessibility Settings…", action: #selector(openAXSettings), keyEquivalent: "")
                .target = self
        }
        if sessions > 0 {
            menu.addItem(withTitle: "Disconnect Remote Session", action: #selector(disconnect), keyEquivalent: "")
                .target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Sigil Host", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
    }

    @objc private func openScreenSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    @objc private func openAXSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func disconnect() {
        for s in Hub.shared.all { s.close(reason: "disconnected from the menu bar") }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard serving else { return }
        for s in Hub.shared.all { s.close(reason: "app quitting") }
        unlink(HostIPC.socketPath)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
