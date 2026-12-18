import AppKit
import Foundation
import IOKit.pwr_mgt

/// Active sessions, plus what they share: cursor tracking, clipboard
/// watching and the display-sleep assertion. Main-thread timers.
final class Hub {
    static let shared = Hub()
    private let lock = NSLock()
    private var sessions: [ObjectIdentifier: Session] = [:]
    var onChange: (() -> Void)?
    private var assertion: IOPMAssertionID = 0
    let cursor = CursorTracker()
    let clipboard = ClipboardMonitor()
    private var reconfigPending = false

    /// Main thread, once at launch: follow resolution/arrangement changes.
    func watchDisplays() {
        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            guard !flags.contains(.beginConfigurationFlag) else { return }
            DispatchQueue.main.async { Hub.shared.displaysChanged() }
        }, nil)
    }

    private func displaysChanged() {
        guard !reconfigPending else { return }
        reconfigPending = true
        // Coalesce the burst of per-display callbacks; let the mode settle.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.reconfigPending = false
            for s in self.all { s.displayChanged() }
        }
    }

    var all: [Session] {
        lock.lock()
        defer { lock.unlock() }
        return Array(sessions.values)
    }

    func add(_ s: Session) {
        lock.lock()
        let previous = Array(sessions.values)
        sessions[ObjectIdentifier(s)] = s
        lock.unlock()
        // One streaming client at a time: a reconnecting phone replaces its
        // stale session instead of leaving it holding the display.
        for old in previous { old.close(reason: "replaced by a new session") }
        DispatchQueue.main.async { self.update() }
    }

    func remove(_ s: Session) {
        lock.lock()
        sessions[ObjectIdentifier(s)] = nil
        lock.unlock()
        DispatchQueue.main.async { self.update() }
    }

    private func update() {
        let active = !all.isEmpty
        if active && assertion == 0 {
            // Wake a sleeping display (as Sigil does with DPMS on Hyprland) and keep
            // it awake while someone is watching it. Released when the last session ends.
            var wake: IOPMAssertionID = 0
            IOPMAssertionDeclareUserActivity("Sigil remote session" as CFString, kIOPMUserActiveLocal, &wake)
            IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Sigil remote session" as CFString, &assertion)
            cursor.start()
            clipboard.start()
        } else if !active && assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
            cursor.stop()
            clipboard.stop()
        }
        onChange?()
    }
}

struct CursorImage {
    let id: UInt32
    let width: UInt32
    let height: UInt32
    let hotX: Int32
    let hotY: Int32
    let bgra: [UInt8]
}

/// Polls the system cursor (shape at 30 Hz, position at 60 Hz) and
/// forwards changes to sessions. Shapes are rendered at each session's
/// output scale so they line up with the captured pixels.
final class CursorTracker {
    private var timer: Timer?
    private var tick = 0
    private var nextId: UInt32 = 0
    private var shapes: [Int: (hash: Int, image: CursorImage)] = [:]  // key: scale x1000
    private var lastLocation = CGPoint(x: -1, y: -1)

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        shapes.removeAll()
    }

    /// The current shape at `scale`, rendering it if needed. Main thread.
    func shape(scale: Double) -> CursorImage? {
        let key = Int((scale * 1000).rounded())
        if let s = shapes[key] { return s.image }
        refreshShape(scaleKey: key)
        return shapes[key]?.image
    }

    private func poll() {
        let sessions = Hub.shared.all
        guard !sessions.isEmpty else { return }
        tick += 1
        if tick % 2 == 0 {
            let scales = Set(sessions.compactMap { $0.cursorScaleKey })
            for key in scales {
                if let changed = refreshShape(scaleKey: key) {
                    for s in sessions where s.cursorScaleKey == key { s.sendCursorShape(changed) }
                }
            }
        }
        let loc = CGEvent(source: nil)?.location ?? .zero
        if loc != lastLocation {
            lastLocation = loc
            for s in sessions { s.sendCursorPosition(globalPoint: loc) }
        }
    }

    /// Re-render; returns the image when its pixels changed.
    @discardableResult
    private func refreshShape(scaleKey: Int) -> CursorImage? {
        let cursor = NSCursor.currentSystem ?? NSCursor.arrow
        let scale = Double(scaleKey) / 1000
        let image = cursor.image
        let w = min(1024, max(1, Int((image.size.width * scale).rounded())))
        let h = min(1024, max(1, Int((image.size.height * scale).rounded())))
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        image.draw(in: NSRect(x: 0, y: 0, width: w, height: h), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let data = ctx.data else { return nil }
        let bytes = Array(UnsafeRawBufferPointer(start: data, count: w * h * 4))
        let hotX = Int32(min(max(0, (cursor.hotSpot.x * scale).rounded()), Double(w - 1)))
        let hotY = Int32(min(max(0, (cursor.hotSpot.y * scale).rounded()), Double(h - 1)))
        var hasher = Hasher()
        hasher.combine(bytes)
        hasher.combine(hotX)
        hasher.combine(hotY)
        let hash = hasher.finalize()
        if let old = shapes[scaleKey], old.hash == hash { return nil }
        nextId &+= 1
        let img = CursorImage(id: nextId, width: UInt32(w), height: UInt32(h), hotX: hotX, hotY: hotY, bgra: bytes)
        shapes[scaleKey] = (hash, img)
        return img
    }
}

/// Watches the general pasteboard for new text and offers it to sessions.
/// Contents are read only when the client explicitly requests them.
final class ClipboardMonitor {
    /// The general pasteboard; a private named one in test-pattern mode so
    /// tests never touch what the person at the Mac has copied.
    static let pasteboard: NSPasteboard =
        TestPattern.enabled ? NSPasteboard(name: NSPasteboard.Name("dev.omarchy.sigil.host.test")) : .general
    private var timer: Timer?
    private var changeCount = ClipboardMonitor.pasteboard.changeCount
    /// The change we made ourselves when the client sent text; not echoed back.
    var ownChange = -1

    var hasText: Bool { ClipboardMonitor.pasteboard.availableType(from: [.string]) != nil }

    func start() {
        guard timer == nil else { return }
        changeCount = ClipboardMonitor.pasteboard.changeCount
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func poll() {
        let c = ClipboardMonitor.pasteboard.changeCount
        guard c != changeCount else { return }
        changeCount = c
        guard c != ownChange, hasText else { return }
        for s in Hub.shared.all { s.offerClipboard() }
    }

    static func readText() -> String? {
        if Thread.isMainThread { return pasteboard.string(forType: .string) }
        return DispatchQueue.main.sync { pasteboard.string(forType: .string) }
    }

    static func writeText(_ text: String) {
        DispatchQueue.main.async {
            let pb = pasteboard
            pb.clearContents()
            pb.setString(text, forType: .string)
            Hub.shared.clipboard.ownChange = pb.changeCount
        }
    }
}
