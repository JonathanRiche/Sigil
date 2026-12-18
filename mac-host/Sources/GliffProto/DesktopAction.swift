// Sigil's typed desktop actions, as the Sigil core sends them over SSH.
//
// The core (core/src/desktop.rs) runs `python3 -c '<desktop.py>' <kind> <identity>`
// on an auxiliary channel and reads stdout and the exit status; desktop audio
// (core/src/audio.rs) runs `python3 -c '<audio_helper.py>'`. Those helpers are
// written for Hyprland and PipeWire. On this Mac, `python3` for SSH commands is
// gliff-server (see build-app.sh), which recognises exactly these two helpers
// and answers them natively through Sigil Host.app; everything else is passed
// to the real python3 unchanged.
import Foundation

public enum DesktopAction {
    public static let query = 1
    public static let focusWindow = 2
    public static let previousWorkspace = 3
    public static let nextWorkspace = 4
    public static let selectWorkspace = 5
    public static let volumeUp = 6, volumeDown = 7, mute = 8
    public static let playPause = 9, next = 10, previous = 11
    public static let brightnessUp = 12, brightnessDown = 13
    public static let launcher = 14
    public static let insertText = 15
    public static let appIcon = 16
    public static let listApps = 17
    public static let launchApp = 18
    public static let phoneMoveWorkspace = 19, phoneMoveWindow = 20, phoneReturnAll = 21
    /// Internal to the core's connect path: wake displays before mirroring.
    public static let wakeDisplays = 22

    /// Mirrors `Action::new` in core/src/desktop.rs (plus the internal kind 22).
    /// Kind 15 text travels on stdin, so its identity here is always empty.
    public static func valid(kind: Int, identity: String) -> Bool {
        switch kind {
        case focusWindow: return windowAddress(identity)
        case selectWorkspace:
            return (1...9).contains(identity.utf8.count) && identity.utf8.allSatisfy { (48...57).contains($0) }
        case appIcon, launchApp: return appClass(identity)
        case phoneMoveWorkspace:
            guard let slash = identity.firstIndex(of: "/") else { return false }
            let id = identity[..<slash], output = identity[identity.index(after: slash)...]
            return (1...9).contains(id.utf8.count) && id.utf8.allSatisfy { (48...57).contains($0) }
                && id.utf8.contains { $0 != 48 } && gliffOutput(String(output))
        case phoneMoveWindow:
            guard let slash = identity.firstIndex(of: "/") else { return false }
            return windowAddress(String(identity[..<slash])) && gliffOutput(String(identity[identity.index(after: slash)...]))
        case phoneReturnAll: return gliffOutput(identity)
        case 1, 3, 4, 6...15, 17, wakeDisplays: return identity.isEmpty
        default: return false
        }
    }

    /// `0x` plus 1..16 hex digits.
    public static func windowAddress(_ s: String) -> Bool {
        let u = Array(s.utf8)
        guard (3...18).contains(u.count), u[0] == 48, u[1] == 120 else { return false }
        return u[2...].allSatisfy(isHex)
    }

    /// Window class / application id: `[A-Za-z0-9][A-Za-z0-9._-]{0,127}`.
    public static func appClass(_ s: String) -> Bool {
        let u = Array(s.utf8)
        guard (1...128).contains(u.count), isAlnum(u[0]) else { return false }
        return u.allSatisfy { isAlnum($0) || $0 == 46 || $0 == 95 || $0 == 45 }
    }

    public static func gliffOutput(_ s: String) -> Bool {
        guard s.hasPrefix("gliff-") else { return false }
        let pid = s.utf8.dropFirst(6)
        return (1...10).contains(pid.count) && pid.allSatisfy { (48...57).contains($0) }
    }

    static func isAlnum(_ c: UInt8) -> Bool { (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) }
    static func isHex(_ c: UInt8) -> Bool { (48...57).contains(c) || (65...70).contains(c) || (97...102).contains(c) }

    /// Turn an untrusted name into an app class, or nil (e.g. an app without a bundle id).
    public static func sanitizedClass(_ s: String) -> String? {
        var out = String(s.unicodeScalars.map { c -> Character in
            let v = c.value
            let ok = (48...57).contains(v) || (65...90).contains(v) || (97...122).contains(v) || v == 46 || v == 95 || v == 45
            return ok ? Character(c) : "-"
        })
        while let f = out.utf8.first, !isAlnum(f) { out.removeFirst() }
        if out.utf8.count > 128 { out = String(out.prefix(128)) }
        return appClass(out) ? out : nil
    }

    /// Printable display text, at most `maxBytes` of UTF-8, never split inside a character.
    public static func displayText(_ s: String, maxBytes: Int) -> String {
        var out = ""
        var used = 0
        for ch in s {
            guard !ch.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0.value == 0x2028 || $0.value == 0x2029 })
            else { continue }
            let n = String(ch).utf8.count
            if used + n > maxBytes { break }
            out.append(ch)
            used += n
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Kind 16 reply: [label length u8][UTF-8 label <= 64 bytes][PNG <= 60000 bytes, optional].
    public static func iconPayload(label: String, png: [UInt8]?) -> [UInt8]? {
        let l = Array(displayText(label, maxBytes: 64).utf8)
        let image = (png?.count ?? 0) <= 60000 ? (png ?? []) : []
        if l.isEmpty && image.isEmpty { return nil }
        return [UInt8(l.count)] + l + image
    }

    /// Kind 17 reply: JSON `[[id, name], ...]` sorted by name, unique ids, at most
    /// 400 entries and 60000 bytes (trimmed 20 at a time, as the Linux helper does).
    public static func appListJSON(_ apps: [(id: String, name: String)]) -> [UInt8] {
        var seen = Set<String>()
        var items: [(String, String)] = []
        for a in apps {
            let name = displayText(a.name, maxBytes: 192)
            let trimmed = String(name.prefix(64))
            guard appClass(a.id), !trimmed.isEmpty, seen.insert(a.id).inserted else { continue }
            items.append((a.id, trimmed))
        }
        items.sort { ($0.1.lowercased(), $0.0) < ($1.1.lowercased(), $1.0) }
        if items.count > 400 { items = Array(items.prefix(400)) }
        func encode(_ list: [(String, String)]) -> [UInt8] {
            let data = (try? JSONSerialization.data(withJSONObject: list.map { [$0.0, $0.1] }, options: [])) ?? Data("[]".utf8)
            return Array(data)
        }
        var encoded = encode(items)
        while encoded.count > 60000 && !items.isEmpty {
            items = Array(items.dropLast(min(20, items.count)))
            encoded = encode(items)
        }
        return encoded
    }
}

/// What a Sigil client calls a window "address" on this host.
/// A window is its CGWindowID; a running app with no window on screen (hidden,
/// minimised, on another Space, or windowless like Finder) is 2^32 + its pid,
/// so focusing it activates the app the way clicking it in the Dock does.
public enum MacAddress: Equatable {
    case window(UInt32)
    case app(Int32)

    public var string: String {
        switch self {
        case let .window(id): return "0x" + String(id, radix: 16)
        case let .app(pid): return "0x" + String((UInt64(1) << 32) | UInt64(UInt32(bitPattern: pid)), radix: 16)
        }
    }

    public static func parse(_ s: String) -> MacAddress? {
        guard DesktopAction.windowAddress(s), let v = UInt64(s.dropFirst(2), radix: 16) else { return nil }
        if v <= UInt64(UInt32.max) { return v == 0 ? nil : .window(UInt32(v)) }
        let pid = v - (UInt64(1) << 32)
        guard v >> 32 == 1, pid > 0, pid <= UInt64(Int32.max) else { return nil }
        return .app(Int32(pid))
    }
}

/// Recognises the Sigil core's fixed helper invocations among `python3` argument lists.
public enum SigilHelper: Equatable {
    /// `python3 -c '<desktop.py>' <kind> [identity]`
    case action(kind: Int, identity: String)
    /// `python3 -c '<audio_helper.py>'`
    case audio
    /// A Sigil desktop-action invocation with arguments the core would never send.
    case rejected
    /// Anything else: run the real python3.
    case passthrough

    /// First line of core/src/desktop.rs's script and core/src/audio.rs's script.
    public static let desktopMarker = "# Fixed authenticated desktop integration."
    public static let audioMarker = "# Fixed desktop-audio helper on one long-lived channel"

    /// `args` excludes argv[0].
    public static func classify(_ args: [String]) -> SigilHelper {
        guard args.count >= 2, args[0] == "-c" else { return .passthrough }
        let script = args[1]
        if script.hasPrefix(desktopMarker) {
            guard (3...4).contains(args.count), args[2].count <= 3, args[2].allSatisfy({ $0.isASCII && $0.isNumber }),
                  let kind = Int(args[2])
            else { return .rejected }
            let identity = args.count == 4 ? args[3] : ""
            // Kind 15 sends its text on stdin, never as an argument.
            guard DesktopAction.valid(kind: kind, identity: identity) else { return .rejected }
            return .action(kind: kind, identity: identity)
        }
        if script.hasPrefix(audioMarker) {
            return args.count == 2 ? .audio : .rejected
        }
        return .passthrough
    }
}
