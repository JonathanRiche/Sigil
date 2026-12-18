import UIKit

struct RemoteApp: Equatable { let address: String, app: String, title: String, workspace: Int, monitor: Int }
struct RemoteOutput: Equatable { let name: String, width: Int, height: Int, focused: Bool }
struct RemoteWorkspace: Equatable { let id: Int, name: String, monitor: String }
/// Colours of the desktop's active Omarchy theme, as 0xRRGGBB keyed by Omarchy's colour names.
struct RemoteTheme: Equatable, Codable { let name: String, dark: Bool, colors: [String: UInt32] }

/// Desktop metadata from event 11 (RemoteDesktopState.kt). Untrusted display text only.
struct RemoteDesktopState: Equatable {
    let apps: [RemoteApp], outputs: [RemoteOutput], workspaces: [RemoteWorkspace]
    let battery: String?, capabilities: Set<String>, theme: RemoteTheme?

    private static func matches(_ s: String, _ pattern: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }
    private static func clean(_ s: String) -> String { String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(256).map(Character.init)) }
    private static func int(_ any: Any?) -> Int { (any as? NSNumber)?.intValue ?? 0 }

    static func parse(_ text: String) -> RemoteDesktopState? {
        guard text.utf8.count <= 65536, let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let apps: [RemoteApp] = ((root["clients"] as? [Any]) ?? []).prefix(128).compactMap { item in
            guard let c = item as? [String: Any], let address = c["address"] as? String, matches(address, "^0x[0-9a-fA-F]{1,16}$") else { return nil }
            let workspace = (c["workspace"] as? [String: Any]).map { int($0["id"]) } ?? int(c["workspace"])
            return RemoteApp(address: address, app: clean(c["class"] as? String ?? ""), title: clean(c["title"] as? String ?? ""), workspace: workspace, monitor: int(c["monitor"]))
        }
        let outputs: [RemoteOutput] = ((root["outputs"] as? [Any]) ?? []).prefix(32).compactMap { item in
            guard let o = item as? [String: Any], let name = o["name"] as? String, matches(name, "^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$") else { return nil }
            return RemoteOutput(name: name, width: int(o["width"]), height: int(o["height"]), focused: (o["focused"] as? Bool) ?? false)
        }
        let workspaces: [RemoteWorkspace] = ((root["workspaces"] as? [Any]) ?? []).prefix(128).compactMap { item in
            guard let w = item as? [String: Any] else { return nil }
            let id = int(w["id"]); if id < 0 { return nil }
            let monitor = (w["monitor"] as? String).flatMap { matches($0, "^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$") ? $0 : nil } ?? ""
            return RemoteWorkspace(id: id, name: clean(w["name"] as? String ?? ""), monitor: monitor)
        }
        var battery: String?
        if let b = root["battery"] as? [String: Any], let percent = b["percent"] as? NSNumber, (0...100).contains(percent.intValue) { battery = "\(percent.intValue)%" }
        let caps = root["capabilities"] as? [String: Any]
        let capabilities = Set(["overview", "launcher", "volume", "brightness", "media", "text"].filter { (caps?[$0] as? Bool) == true })
        var theme: RemoteTheme?
        if let entry = root["theme"] as? [String: Any], let listed = entry["colors"] as? [String: Any] {
            var colors = [String: UInt32](); var mode: String?
            for (key, value) in listed where colors.count < 64 && matches(key, "^[a-z_]{1,32}$") {
                guard let value = value as? String else { continue }
                if key == "mode" { mode = value }
                else if matches(value, "^#[0-9A-Fa-f]{6}$"), let v = UInt32(value.dropFirst(), radix: 16) { colors[key] = v }
            }
            if let background = colors["background"], colors["foreground"] != nil {
                let r = Int((background >> 16) & 255), g = Int((background >> 8) & 255), bl = Int(background & 255)
                let luminance = (r * 299 + g * 587 + bl * 114) / 1000
                let dark = mode == "dark" ? true : mode == "light" ? false : luminance < 128
                theme = RemoteTheme(name: String(clean(entry["name"] as? String ?? "").prefix(64)), dark: dark, colors: colors)
            }
        }
        return RemoteDesktopState(apps: apps, outputs: outputs, workspaces: workspaces, battery: battery, capabilities: capabilities, theme: theme)
    }
}
