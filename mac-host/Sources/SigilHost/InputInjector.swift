import AppKit
import CoreGraphics
import Foundation
import GliffProto

/// Turns Gliff input (evdev keys/buttons, logical pointer coordinates,
/// Wayland-style axis values) into CGEvents posted at the HID tap. Needs the
/// app's Accessibility permission; without it macOS drops the events.
/// All methods run on `queue`.
final class InputInjector {
    let queue = DispatchQueue(label: "input", qos: .userInteractive)
    private let source = CGEventSource(stateID: .hidSystemState)
    /// Display bounds in global points; pointer coordinates are relative to it.
    private var bounds: CGRect
    private var position: CGPoint
    private var buttons: Set<UInt32> = []
    private var keysDown: Set<UInt32> = []
    private var modifierKeysDown: [UInt32: (ModifierKey, UInt64)] = [:]
    private var capsLock = false
    private var lastClick: (button: UInt32, time: TimeInterval, at: CGPoint, count: Int64)?
    private var scrollRemainder = (x: 0.0, y: 0.0)
    private var repeatTimer: DispatchSourceTimer?
    private var warnedUntrusted = false
    /// Where events go; tests replace it to inspect events without posting.
    var sink: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }

    init(bounds: CGRect) {
        self.bounds = bounds
        position = CGEvent(source: nil)?.location ?? CGPoint(x: bounds.midX, y: bounds.midY)
    }

    func setBounds(_ b: CGRect) { queue.async { self.bounds = b } }

    private func post(_ e: CGEvent?) {
        guard let e else { return }
        if !warnedUntrusted && !Permissions.accessibility {
            warnedUntrusted = true
            Log.info("Accessibility not granted: input events will be dropped by macOS")
        }
        sink(e)
    }

    // MARK: modifiers

    var modifierFlags: CGEventFlags {
        var f = CGEventFlags()
        var device: UInt64 = 0
        for (kind, bit) in modifierKeysDown.values {
            device |= bit
            switch kind {
            case .shift: f.insert(.maskShift)
            case .control: f.insert(.maskControl)
            case .option: f.insert(.maskAlternate)
            case .command: f.insert(.maskCommand)
            case .function: f.insert(.maskSecondaryFn)
            case .capsLock: break
            }
        }
        if capsLock { f.insert(.maskAlphaShift) }
        return CGEventFlags(rawValue: f.rawValue | device)
    }

    // MARK: keyboard

    func key(_ code: UInt32, pressed: Bool) {
        guard let mapped = Keymap.map(evdev: code) else {
            Log.info("unmapped evdev key \(code)")
            return
        }
        switch mapped {
        case let .modifier(vk, kind, bit):
            if kind == .capsLock {
                if pressed { capsLock.toggle() }
            } else if pressed {
                modifierKeysDown[code] = (kind, bit)
            } else {
                modifierKeysDown[code] = nil
            }
            let e = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: pressed)
            e?.type = .flagsChanged
            e?.flags = modifierFlags
            post(e)
        case let .key(vk, numericPad, function):
            let isRepeat = pressed && keysDown.contains(code)
            if pressed { keysDown.insert(code) } else { keysDown.remove(code) }
            postKey(vk, down: pressed, numericPad: numericPad, function: function, autorepeat: isRepeat)
            if pressed && !isRepeat {
                startRepeat(code: code, vk: vk, numericPad: numericPad, function: function)
            } else if !pressed {
                stopRepeat()
            }
        case let .media(nx):
            postMedia(nx, down: pressed)
        }
    }

    private func postKey(_ vk: UInt16, down: Bool, numericPad: Bool, function: Bool, autorepeat: Bool) {
        let e = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: down)
        var flags = modifierFlags
        if numericPad { flags.insert(.maskNumericPad) }
        if function { flags.insert(.maskSecondaryFn) }
        e?.flags = flags
        if autorepeat { e?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        post(e)
    }

    /// macOS does not auto-repeat synthetic key events (a Wayland compositor
    /// repeats on the server side), so repeat the held key here using the
    /// user's own key-repeat settings.
    private func startRepeat(code: UInt32, vk: UInt16, numericPad: Bool, function: Bool) {
        stopRepeat()
        let delay = max(0.15, NSEvent.keyRepeatDelay)
        let interval = max(0.015, NSEvent.keyRepeatInterval)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + delay, repeating: interval)
        t.setEventHandler { [weak self] in
            guard let self, self.keysDown.contains(code) else { self?.stopRepeat(); return }
            self.postKey(vk, down: true, numericPad: numericPad, function: function, autorepeat: true)
        }
        t.resume()
        repeatTimer = t
    }

    private func stopRepeat() {
        repeatTimer?.cancel()
        repeatTimer = nil
    }

    private func postMedia(_ nx: Int32, down: Bool) {
        let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
        let data1 = Int((nx << 16) | ((down ? 0xa : 0xb) << 8))
        DispatchQueue.main.async {
            let e = NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                context: nil, subtype: 8, data1: data1, data2: -1)
            e?.cgEvent?.post(tap: .cghidEventTap)
        }
    }

    // MARK: pointer

    private func mouseButton(_ evdev: UInt32) -> (CGMouseButton, Int64)? {
        switch evdev {
        case 272: return (.left, 0)  // BTN_LEFT
        case 273: return (.right, 1)  // BTN_RIGHT
        case 274: return (.center, 2)  // BTN_MIDDLE
        case 275: return (.center, 3)  // BTN_SIDE (back)
        case 276: return (.center, 4)  // BTN_EXTRA (forward)
        default: return nil
        }
    }

    func motion(x: Double, y: Double) {
        guard x.isFinite, y.isFinite else { return }
        let px = bounds.minX + min(max(x, 0), Double(bounds.width) - 0.01)
        let py = bounds.minY + min(max(y, 0), Double(bounds.height) - 0.01)
        let p = CGPoint(x: px, y: py)
        let type: CGEventType
        var button = CGMouseButton.left
        var number: Int64 = 0
        if buttons.contains(272) {
            type = .leftMouseDragged
        } else if buttons.contains(273) {
            type = .rightMouseDragged
            button = .right
            number = 1
        } else if let other = buttons.compactMap({ mouseButton($0) }).first {
            type = .otherMouseDragged
            button = other.0
            number = other.1
        } else {
            type = .mouseMoved
        }
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        e?.setIntegerValueField(.mouseEventDeltaX, value: Int64((p.x - position.x).rounded()))
        e?.setIntegerValueField(.mouseEventDeltaY, value: Int64((p.y - position.y).rounded()))
        if type == .otherMouseDragged { e?.setIntegerValueField(.mouseEventButtonNumber, value: number) }
        e?.flags = modifierFlags
        position = p
        post(e)
    }

    func button(_ code: UInt32, pressed: Bool) {
        guard let (button, number) = mouseButton(code) else { return }
        if pressed { buttons.insert(code) } else { buttons.remove(code) }
        let type: CGEventType
        switch (button, pressed) {
        case (.left, true): type = .leftMouseDown
        case (.left, false): type = .leftMouseUp
        case (.right, true): type = .rightMouseDown
        case (.right, false): type = .rightMouseUp
        case (_, true): type = .otherMouseDown
        case (_, false): type = .otherMouseUp
        }
        // Double/triple clicks: macOS apps read the click count from the event.
        var count: Int64 = 1
        let now = ProcessInfo.processInfo.systemUptime
        if pressed {
            if let last = lastClick, last.button == code, now - last.time <= NSEvent.doubleClickInterval,
               abs(last.at.x - position.x) <= 4, abs(last.at.y - position.y) <= 4 {
                count = last.count + 1
            }
            lastClick = (code, now, position, count)
        } else if let last = lastClick, last.button == code {
            count = last.count
        }
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: position, mouseButton: button)
        e?.setIntegerValueField(.mouseEventClickState, value: count)
        if button == .center { e?.setIntegerValueField(.mouseEventButtonNumber, value: number) }
        e?.flags = modifierFlags
        post(e)
    }

    /// Gliff/Wayland axis: positive scrolls down/right, in surface pixels.
    /// macOS wheel deltas are positive for up/left, so the sign flips.
    func axis(horizontal: Bool, value: Double, discrete: Int32?, stop: Bool) {
        guard value.isFinite else { return }
        if stop {
            scrollRemainder = (0, 0)
            return
        }
        if let d = discrete, d != 0 {
            let e = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                            wheel1: horizontal ? 0 : -d, wheel2: horizontal ? -d : 0, wheel3: 0)
            e?.flags = modifierFlags
            post(e)
            return
        }
        var dx: Int32 = 0, dy: Int32 = 0
        if horizontal {
            scrollRemainder.x -= value
            dx = Int32(scrollRemainder.x.rounded(.towardZero))
            scrollRemainder.x -= Double(dx)
        } else {
            scrollRemainder.y -= value
            dy = Int32(scrollRemainder.y.rounded(.towardZero))
            scrollRemainder.y -= Double(dy)
        }
        guard dx != 0 || dy != 0 else { return }
        let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)
        e?.flags = modifierFlags
        post(e)
    }

    /// Release everything this session holds (server-side teardown).
    func releaseAll() {
        stopRepeat()
        for code in keysDown {
            if case let .key(vk, np, fn)? = Keymap.map(evdev: code) {
                postKey(vk, down: false, numericPad: np, function: fn, autorepeat: false)
            }
        }
        keysDown.removeAll()
        for code in buttons { button(code, pressed: false) }
        buttons.removeAll()
        if !modifierKeysDown.isEmpty {
            let codes = Array(modifierKeysDown.keys)
            for code in codes { key(code, pressed: false) }
        }
    }
}
