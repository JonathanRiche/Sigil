import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import GliffProto
import IOKit.ps
import IOKit.pwr_mgt

/// Sigil's typed desktop actions (INTERFACE.md "Typed authenticated desktop
/// integration"), answered natively for macOS. Each returns exactly the stdout
/// the Linux helper (core/src/desktop.py) would produce, or an error (the core
/// only sees a failed exit status). Window "addresses" are `MacAddress`es and
/// window classes are bundle identifiers, so the clients' dock, icons, app
/// search and launcher work unchanged.
enum DesktopActions {
    struct Failure: Error { let message: String }

    /// Where synthetic key events go; tests replace it.
    static var sink: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }

    static func run(kind: Int, identity: String, text: [UInt8]) -> Result<[UInt8], Failure> {
        do {
            switch kind {
            case DesktopAction.query: return .success(try onMain { try metadata() })
            case DesktopAction.focusWindow: try onMain { try focus(identity) }
            case DesktopAction.previousWorkspace: try switchSpace(left: true)
            case DesktopAction.nextWorkspace: try switchSpace(left: false)
            case DesktopAction.volumeUp: try media(Keymap.nxSoundUp)
            case DesktopAction.volumeDown: try media(Keymap.nxSoundDown)
            case DesktopAction.mute: try media(Keymap.nxMute)
            case DesktopAction.playPause: try media(Keymap.nxPlay)
            case DesktopAction.next: try media(Keymap.nxNext)
            case DesktopAction.previous: try media(Keymap.nxPrevious)
            case DesktopAction.brightnessUp: try media(Keymap.nxBrightnessUp)
            case DesktopAction.brightnessDown: try media(Keymap.nxBrightnessDown)
            case DesktopAction.launcher: try spotlight()
            case DesktopAction.insertText: try type(text)
            case DesktopAction.appIcon: return .success(try onMain { try icon(forClass: identity) })
            case DesktopAction.listApps: return .success(listApps())
            case DesktopAction.launchApp: try launch(bundleID: identity)
            case DesktopAction.wakeDisplays: return .success(Array(wakeDisplays().utf8))
            case DesktopAction.selectWorkspace:
                throw Failure(message: "macOS Spaces cannot be selected by number")
            case DesktopAction.phoneMoveWorkspace, DesktopAction.phoneMoveWindow, DesktopAction.phoneReturnAll:
                throw Failure(message: "phone-sized screens are not available on a Mac host")
            default:
                throw Failure(message: "unsupported action")
            }
            return .success([])
        } catch let f as Failure {
            return .failure(f)
        } catch {
            return .failure(Failure(message: error.localizedDescription))
        }
    }

    static func onMain<T>(_ f: () throws -> T) throws -> T {
        if Thread.isMainThread { return try f() }
        return try DispatchQueue.main.sync(execute: f)
    }

    // MARK: kind 1, desktop metadata

    struct Window {
        let id: UInt32
        let pid: Int32
        let title: String
        let bounds: CGRect
    }

    /// Normal app windows on screen (layer 0), front to back.
    static func onScreenWindows() -> [Window] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]]
        else { return [] }
        return list.compactMap { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let id = w[kCGWindowNumber as String] as? UInt32,
                  let pid = w[kCGWindowOwnerPID as String] as? Int32,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: b),
                  bounds.width >= 40, bounds.height >= 40,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0
            else { return nil }
            return Window(id: id, pid: pid, title: w[kCGWindowName as String] as? String ?? "", bounds: bounds)
        }
    }

    /// Apps a person sees in the Dock, oldest first so the client's dock order stays put.
    static func regularApps() -> [NSRunningApplication] {
        let me = getpid()
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != me }
            .sorted { ($0.launchDate ?? .distantPast, $0.processIdentifier) < ($1.launchDate ?? .distantPast, $1.processIdentifier) }
    }

    static func appClass(_ app: NSRunningApplication) -> String {
        if let id = app.bundleIdentifier, DesktopAction.appClass(id) { return id }
        return DesktopAction.sanitizedClass(app.executableURL?.lastPathComponent ?? app.localizedName ?? "") ?? "app"
    }

    static func metadata() throws -> [UInt8] {
        let displays = Displays.all()
        let windows = onScreenWindows()
        let apps = regularApps()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        func displayIndex(_ r: CGRect) -> Int {
            let c = CGPoint(x: r.midX, y: r.midY)
            return displays.firstIndex { $0.bounds.contains(c) } ?? displays.firstIndex { $0.isMain } ?? 0
        }
        var clients: [[String: Any]] = []
        for app in apps {
            let cls = appClass(app)
            let mine = windows.filter { $0.pid == app.processIdentifier }.sorted { $0.id < $1.id }
            if mine.isEmpty {
                // Hidden, minimised, on another Space or windowless: the app itself,
                // focused the way a Dock click would.
                clients.append([
                    "address": MacAddress.app(app.processIdentifier).string, "class": cls,
                    "title": app.isHidden ? "Hidden" : "", "workspace": 1,
                    "monitor": displays.firstIndex { $0.isMain } ?? 0,
                ])
            }
            for w in mine.prefix(16) {
                clients.append([
                    "address": MacAddress.window(w.id).string, "class": cls,
                    "title": DesktopAction.displayText(w.title.isEmpty ? (app.localizedName ?? "") : w.title, maxBytes: 256),
                    "workspace": 1, "monitor": displayIndex(w.bounds),
                ])
            }
            if clients.count >= 128 { break }
        }
        // The focused output: where the frontmost app's frontmost window is, else the main display.
        let focusedIndex = windows.first { $0.pid == front }.map { displayIndex($0.bounds) }
            ?? displays.firstIndex { $0.isMain } ?? 0
        let outputs: [[String: Any]] = displays.enumerated().map { i, d in
            ["name": d.name, "width": Int(d.pixelWidth), "height": Int(d.pixelHeight), "scale": d.scale, "focused": i == focusedIndex]
        }
        let result: [String: Any] = [
            "clients": Array(clients.prefix(128)),
            "outputs": Array(outputs.prefix(32)),
            "workspaces": [[String: Any]](),
            "battery": battery() ?? NSNull(),
            "theme": NSNull(),
            "capabilities": [
                "overview": false,
                "launcher": true,
                "volume": true,
                "brightness": displays.contains { CGDisplayIsBuiltin($0.id) != 0 },
                "media": true,
                "text": Permissions.accessibility,
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        guard data.count <= 65536 else { throw Failure(message: "projected metadata too large") }
        return Array(data)
    }

    /// The internal battery as the Linux helper reports one, or nil (a Mac mini has none).
    static func battery() -> [String: Any]? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0
            else { continue }
            let percent = Swift.max(0, Swift.min(100, current * 100 / max))
            let charging = d[kIOPSIsChargingKey] as? Bool ?? false
            let onAC = d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            let status = percent >= 100 && onAC ? "Full" : charging ? "Charging" : onAC ? "Not charging" : "Discharging"
            return ["percent": percent, "status": status]
        }
        return nil
    }

    // MARK: kind 2, focus

    static func focus(_ identity: String) throws {
        guard let address = MacAddress.parse(identity) else { throw Failure(message: "invalid window address") }
        switch address {
        case let .app(pid):
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
                throw Failure(message: "application no longer running")
            }
            activate(app, reopen: true)
        case let .window(id):
            guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id)) as? [[String: Any]])?.first,
                  let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated
            else { throw Failure(message: "window no longer exists") }
            let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
            activate(app, reopen: false)
            raise(pid: pid, title: info[kCGWindowName as String] as? String, bounds: bounds)
        }
    }

    /// Bring an app forward. A background agent cannot rely on `activate` alone
    /// (macOS 14 cooperative activation), so the Accessibility frontmost
    /// attribute is set as well; `reopen` asks LaunchServices to reopen it,
    /// which shows a window for an app that has none, as a Dock click does.
    static func activate(_ app: NSRunningApplication, reopen: Bool) {
        if app.isHidden { app.unhide() }
        if reopen, let url = app.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
        }
        app.activate(options: [.activateAllWindows])
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    /// Raise the AX window matching a CG window (same frame, else same title).
    static func raise(pid: Int32, title: String?, bounds: CGRect?) {
        let element = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement]
        else { return }
        func frame(_ w: AXUIElement) -> CGRect? {
            var p: CFTypeRef?, s: CFTypeRef?
            guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &p) == .success,
                  AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &s) == .success,
                  let pv = p, let sv = s
            else { return nil }
            var point = CGPoint.zero, size = CGSize.zero
            AXValueGetValue(pv as! AXValue, .cgPoint, &point)
            AXValueGetValue(sv as! AXValue, .cgSize, &size)
            return CGRect(origin: point, size: size)
        }
        func name(_ w: AXUIElement) -> String? {
            var t: CFTypeRef?
            return AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t) == .success ? t as? String : nil
        }
        let match = windows.first { w in
            guard let b = bounds, let f = frame(w) else { return false }
            return abs(f.minX - b.minX) < 2 && abs(f.minY - b.minY) < 2 && abs(f.width - b.width) < 2 && abs(f.height - b.height) < 2
        } ?? windows.first { w in title.map { !$0.isEmpty && name(w) == $0 } ?? false }
        guard let w = match else { return }
        AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(w, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }

    // MARK: keys

    static func requireAccessibility() throws {
        guard Permissions.accessibility else {
            throw Failure(message: "Sigil Host needs Accessibility permission")
        }
    }

    static func key(_ vk: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: down)
            e?.flags = flags
            if let e { sink(e) }
        }
    }

    /// Mission Control's "Move left/right a space" (Control-Left/Right; arrows carry Fn).
    static func switchSpace(left: Bool) throws {
        try requireAccessibility()
        key(left ? 0x7B : 0x7C, flags: [.maskControl, .maskSecondaryFn])
    }

    /// Spotlight (Command-Space), the Mac's launcher.
    static func spotlight() throws {
        try requireAccessibility()
        key(0x31, flags: .maskCommand)
    }

    /// Media and system keys as NX_SYSDEFINED events, like the keyboard's own.
    static func media(_ nx: Int32) throws {
        try requireAccessibility()
        try onMain {
            for down in [true, false] {
                let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
                let data1 = Int((nx << 16) | ((down ? 0xa : 0xb) << 8))
                guard let e = NSEvent.otherEvent(
                    with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                    context: nil, subtype: 8, data1: data1, data2: -1)?.cgEvent
                else { throw Failure(message: "could not create media key event") }
                sink(e)
            }
        }
    }

    /// Kind 15: type committed text into the focused app. Newlines are Return,
    /// tabs are Tab, everything else goes as Unicode strings of up to 20 UTF-16 units.
    static func type(_ bytes: [UInt8]) throws {
        guard !bytes.isEmpty, bytes.count <= HostIPC.maxText, !bytes.contains(0),
              let text = String(bytes: bytes, encoding: .utf8)
        else { throw Failure(message: "invalid text input") }
        try requireAccessibility()
        let source = CGEventSource(stateID: .hidSystemState)
        var chunk: [UniChar] = []
        func flushChunk() {
            guard !chunk.isEmpty else { return }
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                chunk.withUnsafeBufferPointer { e?.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
                if let e { sink(e) }
            }
            chunk.removeAll()
            usleep(2000)
        }
        for ch in text {
            if ch == "\n" || ch == "\r\n" || ch == "\r" || ch == "\t" {
                flushChunk()
                key(ch == "\t" ? 0x30 : 0x24, flags: [])
                usleep(2000)
                continue
            }
            let units = Array(String(ch).utf16)
            if chunk.count + units.count > 20 { flushChunk() }
            chunk += units
        }
        flushChunk()
    }

    // MARK: kinds 16-18, apps

    /// Folders scanned for applications, plus Finder (which lives in CoreServices).
    static var appFolders: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities"]
            .map { URL(fileURLWithPath: $0) } + [home.appendingPathComponent("Applications")]
    }

    struct AppEntry {
        let id: String
        let name: String
        let url: URL
    }

    static func appEntry(_ url: URL) -> AppEntry? {
        guard let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any],
              let id = info["CFBundleIdentifier"] as? String, DesktopAction.appClass(id),
              ["APPL", "FNDR"].contains(info["CFBundlePackageType"] as? String ?? "APPL"),  // Finder is FNDR
              !boolValue(info["LSUIElement"]), !boolValue(info["LSBackgroundOnly"])
        else { return nil }
        var name = FileManager.default.displayName(atPath: url.path)
        if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
        return AppEntry(id: id, name: name, url: url)
    }

    static func boolValue(_ v: Any?) -> Bool {
        if let b = v as? Bool { return b }
        if let s = v as? String { return s == "1" || s.lowercased() == "true" || s.lowercased() == "yes" }
        if let n = v as? NSNumber { return n.boolValue }
        return false
    }

    /// Installed applications: the folders above (and one level of subfolders),
    /// plus running apps from elsewhere, de-duplicated by bundle id.
    static func installedApps() -> [AppEntry] {
        let fm = FileManager.default
        var urls: [URL] = [URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")]
        for folder in appFolders {
            guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                          options: [.skipsHiddenFiles])
            else { continue }
            for item in items.prefix(2048) {
                if item.pathExtension == "app" {
                    urls.append(item)
                } else if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                          !["Utilities"].contains(item.lastPathComponent) {
                    let inner = (try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                    urls += inner.prefix(256).filter { $0.pathExtension == "app" }
                }
            }
        }
        let running = (try? onMain { regularApps().compactMap { $0.bundleURL } }) ?? []
        urls += running
        var seen = Set<String>()
        return urls.compactMap(appEntry).filter { seen.insert($0.id).inserted }
    }

    static func listApps() -> [UInt8] {
        DesktopAction.appListJSON(installedApps().map { ($0.id, $0.name) })
    }

    /// Kind 16: display name and a 96x96 PNG icon for a window class (a bundle id here).
    static func icon(forClass cls: String) throws -> [UInt8] {
        let running = regularApps().first { appClass($0) == cls }
        let url = running?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: cls)
        guard url != nil || running != nil else { throw Failure(message: "no application for \(cls)") }
        var label = running?.localizedName ?? ""
        if label.isEmpty, let url {
            label = FileManager.default.displayName(atPath: url.path)
            if label.hasSuffix(".app") { label = String(label.dropLast(4)) }
        }
        let image = running?.icon ?? url.map { NSWorkspace.shared.icon(forFile: $0.path) }
        guard let payload = DesktopAction.iconPayload(label: label, png: image.flatMap { png($0, pixels: 96) }) else {
            throw Failure(message: "no name or icon for \(cls)")
        }
        return payload
    }

    static func png(_ image: NSImage, pixels: Int) -> [UInt8]? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        rep.size = NSSize(width: pixels, height: pixels)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.representation(using: .png, properties: [:]), data.count <= 60000 else { return nil }
        return Array(data)
    }

    /// Kind 18: open (or bring forward) an application by bundle id.
    static func launch(bundleID: String) throws {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID), appEntry(url) != nil
        else { throw Failure(message: "application not found") }
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        var launched: NSRunningApplication?
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { app, error in
            launched = app
            failure = error
            done.signal()
        }
        guard done.wait(timeout: .now() + 6) == .success else { throw Failure(message: "application launch timed out") }
        if let failure { throw Failure(message: failure.localizedDescription) }
        if let app = launched {
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
    }

    // MARK: kind 22, wake

    /// Before mirroring: wake sleeping displays as a key press would and wait
    /// (bounded) until they are awake. Prints the Linux helper's verdicts.
    static func wakeDisplays() -> String {
        func asleep() -> Bool { Displays.all().contains { CGDisplayIsAsleep($0.id) != 0 } }
        guard asleep() else { return "awake" }
        var id: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("Sigil remote session" as CFString, kIOPMUserActiveLocal, &id)
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            usleep(250_000)
            if !asleep() {
                usleep(500_000)  // let the mode settle before capture starts
                return "woke"
            }
        }
        return "asleep"
    }
}
