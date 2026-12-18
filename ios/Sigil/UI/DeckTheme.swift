import UIKit

extension UIColor {
    convenience init(argb: UInt32) {
        self.init(red: CGFloat((argb >> 16) & 255) / 255, green: CGFloat((argb >> 8) & 255) / 255,
                  blue: CGFloat(argb & 255) / 255, alpha: CGFloat((argb >> 24) & 255) / 255)
    }
    convenience init(rgb: UInt32) { self.init(argb: 0xff00_0000 | rgb) }
    var rgba: (CGFloat, CGFloat, CGFloat, CGFloat) { var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0; getRed(&r, green: &g, blue: &b, alpha: &a); return (r, g, b, a) }
    func mix(_ other: UIColor, _ amount: CGFloat) -> UIColor {
        let a = rgba, b = other.rgba
        return UIColor(red: a.0 + (b.0 - a.0) * amount, green: a.1 + (b.1 - a.1) * amount, blue: a.2 + (b.2 - a.2) * amount, alpha: 1)
    }
    var brightness255: Int { let c = rgba; return Int((c.0 * 299 + c.1 * 587 + c.2 * 114) / 1000 * 255) }
    func darkened(_ f: CGFloat) -> UIColor { let c = rgba; return UIColor(red: c.0 * f, green: c.1 * f, blue: c.2 * f, alpha: c.3) }
    func lightened(_ d: CGFloat) -> UIColor { let c = rgba; return UIColor(red: min(1, c.0 + d), green: min(1, c.1 + d), blue: min(1, c.2 + d), alpha: c.3) }
}

/// App-wide fixed colours (DeckUi.kt).
enum Palette {
    static let panel = UIColor(argb: 0xff141417)
    static let field = UIColor(argb: 0xff232327)
    static let text = UIColor(argb: 0xfff1f1f3)
    static let dim = UIColor(argb: 0xff9a9aa2)
    static let accent = UIColor(argb: 0xff2fc6c8)
    static let onAccent = UIColor(argb: 0xff04292a)
    static let stroke = UIColor(argb: 0x26ffffff)
    static let danger = UIColor(argb: 0xffff6b6f)
    static let amber = UIColor(argb: 0xffe0b25a)
    static let idleDot = UIColor(argb: 0xff5c5c66)
}

/// Colours for the control deck: graphite, aluminium, or the connected desktop's Omarchy theme (DeckTheme.kt).
struct DeckTheme {
    static let auto = "auto", dark = "dark", light = "light", omarchy = "omarchy"
    let isDark: Bool
    let deck, keyTop, keyBottom, keyDown, keyEdge, keyShine, label, dim, rail, railDown, railIcon, pad, padLine, hint, onDeck, accent, accentDown, onAccent, danger: UIColor

    init(dark: Bool, palette: [String: UInt32]?) {
        isDark = dark
        func pick(_ night: UInt32, _ day: UInt32) -> UIColor { UIColor(argb: dark ? night : day) }
        let base = palette?["background"].map { UIColor(rgb: $0) }
        let ink = palette?["foreground"].map { UIColor(rgb: $0) }
        func tone(_ amount: CGFloat, _ night: UInt32, _ day: UInt32) -> UIColor {
            if let base, let ink { return base.mix(ink, amount) }
            return pick(night, day)
        }
        let white = UIColor.white, black = UIColor.black
        deck = base ?? pick(0xff0c0c0e, 0xff9c9b97)
        keyTop = (base != nil && !dark) ? base!.mix(white, 0.75) : tone(0.13, 0xff262629, 0xfff6f5f1)
        keyBottom = (base != nil && !dark) ? base!.mix(white, 0.5) : tone(0.08, 0xff1c1c1f, 0xffe7e6e1)
        keyDown = tone(0.03, 0xff141416, 0xffd2d1cc)
        keyEdge = base.map { $0.mix(black, dark ? 0.7 : 0.3) } ?? pick(0xff000000, 0xff7b7a76)
        keyShine = pick(0x16ffffff, 0xffffffff)
        label = (base != nil && ink != nil) ? ink!.mix(dark ? white : black, 0.25) : pick(0xfff1f1f3, 0xff4a494e)
        self.dim = tone(0.62, 0xff9a9aa2, 0xff6b6a6f)
        rail = tone(0.09, 0xff1a1a1d, 0xffadaca7)
        railDown = tone(0.2, 0xff2c2c31, 0xffc6c5c0)
        railIcon = (ink != nil && base != nil) ? ink!.mix(dark ? white : black, 0.2) : pick(0xffd4d4da, 0xfffafaf8)
        pad = (base != nil && !dark) ? base!.mix(white, 0.6) : tone(0.04, 0xff131315, 0xffe6e5e1)
        padLine = pick(0x24ffffff, 0x99ffffff)
        hint = tone(0.42, 0xff6c6c76, 0xff84837e)
        onDeck = tone(0.6, 0xff8c8c96, 0xfff2f1ed)
        let themedAccent = palette?["accent"].map { UIColor(rgb: $0) }
        accent = themedAccent ?? Palette.accent
        accentDown = accent.mix(black, 0.2)
        if themedAccent == nil { onAccent = Palette.onAccent }
        else { onAccent = accent.brightness255 > 140 ? accent.mix(black, 0.82) : white }
        danger = palette?["red"].map { UIColor(rgb: $0) } ?? UIColor(argb: 0xffff5a5f)
    }

    static var mode: String { UserDefaults.standard.string(forKey: "deck_theme") ?? auto }
    static func setMode(_ value: String) { UserDefaults.standard.set(value, forKey: "deck_theme") }

    private static var remote: RemoteTheme?
    private static var restored = false
    static func remembered() -> RemoteTheme? {
        if remote == nil && !restored {
            restored = true
            if let data = UserDefaults.standard.data(forKey: "omarchy_theme") { remote = try? JSONDecoder().decode(RemoteTheme.self, from: data) }
        }
        return remote
    }
    static var remoteName: String { remembered()?.name ?? "" }
    /// Record the desktop's theme; true when it differs from the one already held.
    static func acceptRemote(_ theme: RemoteTheme?) -> Bool {
        guard let theme, theme != remembered() else { return false }
        remote = theme
        if let data = try? JSONEncoder().encode(theme) { UserDefaults.standard.set(data, forKey: "omarchy_theme") }
        return true
    }
    static func current(_ traits: UITraitCollection) -> DeckTheme {
        let night = traits.userInterfaceStyle != .light
        switch mode {
        case dark: return DeckTheme(dark: true, palette: nil)
        case light: return DeckTheme(dark: false, palette: nil)
        case omarchy: return remembered().map { DeckTheme(dark: $0.dark, palette: $0.colors) } ?? DeckTheme(dark: night, palette: nil)
        default: return DeckTheme(dark: night, palette: nil)
        }
    }
}
