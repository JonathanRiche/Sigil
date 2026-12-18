import AppKit
import ApplicationServices
import CoreGraphics
import Security

/// One active display as Gliff sees an "output".
struct DisplayInfo {
    let id: CGDirectDisplayID
    /// Global bounds in points (top-left origin), the space CGEvent uses.
    let bounds: CGRect
    /// Captured size in physical pixels.
    let pixelWidth: UInt32
    let pixelHeight: UInt32
    /// Pixels per point.
    let scale: Double
    let isMain: Bool

    /// Output name used in HelloAck and accepted by --output.
    var name: String { "display-\(id)" }
    var scaleMilli: UInt32 { UInt32((scale * 1000).rounded()) }
}

enum Displays {
    static func all() -> [DisplayInfo] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).compactMap(info)
    }

    static func info(_ id: CGDirectDisplayID) -> DisplayInfo? {
        guard let mode = CGDisplayCopyDisplayMode(id) else { return nil }
        let bounds = CGDisplayBounds(id)
        let pw = UInt32(mode.pixelWidth), ph = UInt32(mode.pixelHeight)
        guard pw >= 2, ph >= 2, bounds.width > 0 else { return nil }
        return DisplayInfo(
            id: id, bounds: bounds, pixelWidth: pw, pixelHeight: ph,
            scale: Double(pw) / Double(bounds.width), isMain: CGDisplayIsMain(id) != 0)
    }

    /// `--output auto`: the display under the pointer, else the main display.
    static func select(name: String?) -> DisplayInfo? {
        let list = all()
        if let name { return list.first { $0.name == name } }
        let mouse = CGEvent(source: nil)?.location ?? .zero
        return list.first { $0.bounds.contains(mouse) } ?? list.first { $0.isMain } ?? list.first
    }
}

enum Permissions {
    /// This app's signing team identifier, or "adhoc".
    static var signingTeam: String {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
        else { return "adhoc" }
        return team
    }

    static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }
    static var accessibility: Bool { AXIsProcessTrusted() }

    /// Ask once per install: macOS adds the app to both Privacy lists (switched
    /// off) so the person at the Mac only has to switch them on.
    static func requestIfNeeded() {
        // Per signing identity: macOS ties a grant to the code signature, so the
        // first launch under a new identity (ad-hoc -> Apple Development) asks again.
        let key = "permissionPromptShown-" + signingTeam
        // Only when launched as an app (by launchd via LaunchServices). Run from
        // a shell or sshd, the request would be attributed to that process instead.
        guard getppid() == 1, !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        if !screenRecording { _ = CGRequestScreenCaptureAccess() }
        if !accessibility {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
    }
}
