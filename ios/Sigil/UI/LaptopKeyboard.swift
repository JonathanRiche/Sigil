import AudioToolbox
import UIKit

/// US on-screen keyboard: Standard (laptop rows, function row, inverted-T arrows) and Split
/// (phone split proportions, digits on a long press of the top row). Port of LaptopKeyboard.kt.
/// Ordinary keys go down on touch and up on release, so the desktop sees a held key and repeats it.
final class LaptopKeyboard: UIView {
    private struct Cap { var label: String; var code: Int; var weight: CGFloat = 1; var glyph: String? = nil; var alt: Int = 0; var altLabel = "" }
    private enum Item { case cap(Cap); case space(CGFloat); case arrows }
    private struct Row { var items: [Item]; var height: CGFloat = 1 }

    private static let modifierCodes: Set<Int> = [29, 42, 56, 100, 125, 126]
    private static let splitUnits: CGFloat = 1794, splitGap: CGFloat = 484, splitRow: CGFloat = 134
    private static let longPress: TimeInterval = 0.3

    var ready: () -> Bool = { false }
    var key: (Int, Bool, String) -> Void = { _, _, _ in }
    var release: () -> Void = {}
    var systemText: () -> Void = {}
    var changed: (Bool) -> Void = { _ in }
    var gapChanged: (CGRect?) -> Void = { _ in }

    var theme: DeckTheme { didSet { build() } }
    private(set) var split = UserDefaults.standard.object(forKey: "split_keyboard") == nil ? true : UserDefaults.standard.bool(forKey: "split_keyboard")
    var hapticLevel: Int { get { UserDefaults.standard.object(forKey: "haptic_level") as? Int ?? 2 } set { UserDefaults.standard.set(newValue, forKey: "haptic_level") } }
    var soundLevel: Int { get { UserDefaults.standard.object(forKey: "sound_level") as? Int ?? 0 } set { UserDefaults.standard.set(newValue, forKey: "sound_level") } }

    private var rows: [Row] = []
    private var views: [(KeyView, Cap)] = []
    private var modifiers = Set<Int>()
    private var pressed = Set<Int>()
    private var fn = false, symbols = false
    private var commitWaiting: (() -> Void)?
    private let bubble = UILabel()
    private var builtWidth: CGFloat = -1

    init(theme: DeckTheme) {
        self.theme = theme
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        bubble.textAlignment = .center
        bubble.font = .systemFont(ofSize: 26)
        bubble.layer.cornerRadius = 10
        bubble.layer.masksToBounds = true
        bubble.isHidden = true
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    var name: String { split ? "Split" : "Standard" }
    func setSplit(_ value: Bool) {
        guard value != split else { return }
        release(); split = value; symbols = false
        UserDefaults.standard.set(value, forKey: "split_keyboard")
        build(); changed(split)
    }
    func resetInputs() { bubble.isHidden = true; commitWaiting = nil; modifiers.removeAll(); pressed.removeAll(); updateLabels() }

    private func feedback(_ code: Int) {
        Haptics.key(level: hapticLevel)
        if soundLevel > 0 {
            let sound: SystemSoundID = code == 14 || code == 111 ? 1155 : code == 57 || code == 28 ? 1156 : 1104
            AudioServicesPlaySystemSound(sound)
        }
    }
    private func special(_ code: Int) -> Bool { code < 0 || Self.modifierCodes.contains(code) }

    private func activate(_ code: Int) {
        guard ready() else { return }
        switch code {
        case -3: release(); symbols.toggle(); build()
        case -2: release(); fn.toggle(); build()
        case -1: systemText()
        case _ where Self.modifierCodes.contains(code):
            let down: Bool
            if modifiers.contains(code) { modifiers.remove(code); down = false } else { modifiers.insert(code); down = true }
            key(code, down, "laptop-mod:\(code)"); updateLabels()
        default: press(code); lift(code)
        }
    }
    private func press(_ code: Int) { if pressed.insert(code).inserted { key(code, true, "laptop-key:\(code)") } }
    private func lift(_ code: Int) {
        guard pressed.remove(code) != nil else { return }
        key(code, false, "laptop-key:\(code)")
        // Shift applies to one ordinary key, like a phone keyboard; other modifiers stay latched.
        if modifiers.contains(42) { modifiers.remove(42); key(42, false, "laptop-mod:42"); updateLabels() }
    }

    private func describe(_ cap: Cap) -> String {
        switch cap.code {
        case -1: "System text input"; case -2: "Function keys"; case -3: symbols ? "Letters" : "Symbols and navigation"
        case 57: "Space"; case 14: "Backspace"; case 28: "Return"; case 42: "Shift"
        case 103: "Up"; case 108: "Down"; case 105: "Left"; case 106: "Right"; default: cap.label
        }
    }

    private func showPreview(_ view: KeyView) {
        bubble.text = view.label
        bubble.textColor = theme.label
        bubble.backgroundColor = theme.keyTop
        bubble.layer.borderColor = theme.keyShine.cgColor
        bubble.layer.borderWidth = 0.5
        let keyRect = view.frame.insetBy(dx: view.insetX, dy: view.insetY)
        let width = max(keyRect.width, 48)
        bubble.frame = CGRect(x: keyRect.midX - width / 2, y: keyRect.minY - 60, width: width, height: 56)
        bubble.isHidden = false
        bringSubviewToFront(bubble)
    }

    private func makeKey(_ cap: Cap) -> KeyView {
        let view = KeyView(kind: .key, theme: theme)
        let character = cap.label.count == 1 && cap.glyph == nil
        if let glyph = cap.glyph { view.icon = glyph } else { view.label = cap.label }
        view.textSize = character ? (split ? 22 : 18) : (split ? 13 : 11.5)
        view.muted = !character
        view.hint = cap.altLabel
        view.accessibilityLabel = cap.alt != 0 ? "\(describe(cap)), hold for \(cap.altLabel)" : describe(cap)
        if cap.code == -2 { view.lit = fn }
        if cap.code == -3 { view.lit = symbols }
        var tracking = false, alternate = false, committed = false
        var holdItem: DispatchWorkItem?
        let code = cap.code
        let commit: () -> Void = { [weak self] in
            guard let self, tracking, !alternate, !committed else { return }
            committed = true; holdItem?.cancel(); self.press(code); self.lift(code)
        }
        view.touchDown = { [weak self, weak view] in
            guard let self, let view, self.ready() else { return }
            // A second finger landing settles any letter still waiting on its long press.
            self.commitWaiting?(); self.commitWaiting = nil
            tracking = true; alternate = false; committed = false
            self.feedback(code)
            if cap.alt != 0 {
                self.commitWaiting = commit
                let item = DispatchWorkItem { [weak self] in
                    guard let self, tracking, !alternate, !committed, self.ready() else { return }
                    alternate = true; self.feedback(cap.alt); self.bubble.text = cap.altLabel
                    self.press(cap.alt); self.lift(cap.alt)
                }
                holdItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.longPress, execute: item)
            } else if !self.special(code) { self.press(code) }
            if character { self.showPreview(view) }
        }
        view.touchUp = { [weak self] inside in
            guard let self, tracking else { return }
            holdItem?.cancel()
            if cap.alt != 0 {
                self.commitWaiting = nil
                commit()
            } else if !self.special(code) { self.lift(code) }
            else if inside { self.activate(code) }
            tracking = false
            self.bubble.isHidden = true
        }
        return view
    }

    private func updateLabels() {
        let shifted: [String: String] = ["`": "~", "1": "!", "2": "@", "3": "#", "4": "$", "5": "%", "6": "^", "7": "&", "8": "*", "9": "(", "0": ")",
            "-": "_", "=": "+", "[": "{", "]": "}", "\\": "|", ";": ":", "'": "\"", ",": "<", ".": ">", "/": "?"]
        for (view, cap) in views {
            if Self.modifierCodes.contains(cap.code) { view.lit = modifiers.contains(cap.code) }
            if cap.label.count == 1 && cap.glyph == nil {
                view.label = modifiers.contains(42) ? (shifted[cap.label] ?? cap.label.uppercased()) : cap.label
            }
        }
    }

    // MARK: Layout

    private func build() {
        bubble.isHidden = true
        subviews.forEach { $0.removeFromSuperview() }
        views.removeAll(); modifiers.removeAll(); pressed.removeAll(); commitWaiting = nil
        rows = split ? splitRows() : standardRows()
        for row in rows {
            for item in row.items {
                switch item {
                case .cap(let cap): let v = makeKey(cap); addSubview(v); views.append((v, cap))
                case .arrows:
                    for cap in [Cap(label: "←", code: 105, glyph: "left"), Cap(label: "↑", code: 103, glyph: "up"), Cap(label: "↓", code: 108, glyph: "down"), Cap(label: "→", code: 106, glyph: "right")] {
                        let v = makeKey(cap); addSubview(v); views.append((v, cap))
                    }
                case .space: break
                }
            }
        }
        addSubview(bubble)
        updateLabels()
        setNeedsLayout()
    }

    private func standardRows() -> [Row] {
        func caps(_ pairs: [(String, Int)]) -> [Item] { pairs.map { .cap(Cap(label: $0.0, code: $0.1)) } }
        var result: [Row] = []
        if fn { result.append(Row(items: (1...10).map { .cap(Cap(label: "F\($0)", code: 58 + $0)) } + [.cap(Cap(label: "F11", code: 87)), .cap(Cap(label: "F12", code: 88))], height: 0.8)) }
        result.append(Row(items: [.cap(Cap(label: "`", code: 41))] + (1...9).map { .cap(Cap(label: "\($0)", code: $0 + 1)) } +
            [.cap(Cap(label: "0", code: 11)), .cap(Cap(label: "-", code: 12)), .cap(Cap(label: "=", code: 13)), .cap(Cap(label: "⌫", code: 14, weight: 1.5, glyph: "backspace"))]))
        result.append(Row(items: [.cap(Cap(label: "tab", code: 15, weight: 1.5))] + caps([("q", 16), ("w", 17), ("e", 18), ("r", 19), ("t", 20), ("y", 21), ("u", 22), ("i", 23), ("o", 24), ("p", 25), ("[", 26), ("]", 27), ("\\", 43)])))
        result.append(Row(items: [.cap(Cap(label: "caps", code: 58, weight: 1.8))] + caps([("a", 30), ("s", 31), ("d", 32), ("f", 33), ("g", 34), ("h", 35), ("j", 36), ("k", 37), ("l", 38), (";", 39), ("'", 40)]) + [.cap(Cap(label: "return", code: 28, weight: 1.8, glyph: "return"))]))
        result.append(Row(items: [.cap(Cap(label: "shift", code: 42, weight: 2.3, glyph: "shift"))] + caps([("z", 44), ("x", 45), ("c", 46), ("v", 47), ("b", 48), ("n", 49), ("m", 50), (",", 51), (".", 52), ("/", 53)]) + [.cap(Cap(label: "shift", code: 42, weight: 2.3, glyph: "shift"))]))
        result.append(Row(items: [.cap(Cap(label: "fn", code: -2)), .cap(Cap(label: "text", code: -1, glyph: "globe")), .cap(Cap(label: "ctrl", code: 29)), .cap(Cap(label: "alt", code: 56)),
            .cap(Cap(label: "super", code: 125, weight: 1.2)), .cap(Cap(label: "", code: 57, weight: 5)), .cap(Cap(label: "super", code: 126, weight: 1.2)), .cap(Cap(label: "alt", code: 100)), .arrows]))
        return result
    }

    private func splitRows() -> [Row] {
        func keys(_ width: CGFloat, _ pairs: [(String, Int)]) -> [Item] { pairs.map { .cap(Cap(label: $0.0, code: $0.1, weight: width)) } }
        func row(_ left: [Item], _ right: [Item], indent: CGFloat = 0) -> Row {
            Row(items: [.space(indent)] + left + [.space(Self.splitGap)] + right + [.space(indent)])
        }
        let back = Item.cap(Cap(label: "⌫", code: 14, weight: 163, glyph: "backspace"))
        let shift = Item.cap(Cap(label: "shift", code: 42, weight: 163, glyph: "shift"))
        var result: [Row] = []
        if !symbols {
            func top(_ pairs: [(String, Int)], _ first: Int) -> [Item] {
                pairs.enumerated().map { index, pair in
                    let digit = (first + index) % 10
                    return .cap(Cap(label: pair.0, code: pair.1, weight: 131, alt: digit == 0 ? 11 : digit + 1, altLabel: "\(digit)"))
                }
            }
            result.append(row(top([("q", 16), ("w", 17), ("e", 18), ("r", 19), ("t", 20)], 1), top([("y", 21), ("u", 22), ("i", 23), ("o", 24), ("p", 25)], 6)))
            result.append(row(keys(122.6, [("a", 30), ("s", 31), ("d", 32), ("f", 33), ("g", 34)]), keys(122.6, [("g", 34), ("h", 35), ("j", 36), ("k", 37), ("l", 38)]), indent: 42))
            result.append(row([shift] + keys(123, [("z", 44), ("x", 45), ("c", 46), ("v", 47)]), keys(123, [("v", 47), ("b", 48), ("n", 49), ("m", 50)]) + [back]))
        } else {
            result.append(row((1...5).map { .cap(Cap(label: "\($0)", code: $0 + 1, weight: 131)) }, (6...9).map { .cap(Cap(label: "\($0)", code: $0 + 1, weight: 131)) } + [.cap(Cap(label: "0", code: 11, weight: 131))]))
            result.append(row(keys(131, [("`", 41), ("-", 12), ("=", 13), ("[", 26), ("]", 27)]), keys(131, [("\\", 43), (";", 39), ("'", 40), ("/", 53)]) + [.cap(Cap(label: "del", code: 111, weight: 131))]))
            result.append(row(keys(122.6, [("esc", 1), ("tab", 15), ("caps", 58), ("home", 102), ("end", 107)]),
                [.cap(Cap(label: "←", code: 105, weight: 122.6, glyph: "left")), .cap(Cap(label: "↓", code: 108, weight: 122.6, glyph: "down")), .cap(Cap(label: "↑", code: 103, weight: 122.6, glyph: "up")),
                 .cap(Cap(label: "→", code: 106, weight: 122.6, glyph: "right")), .cap(Cap(label: "pgup", code: 104, weight: 122.6))], indent: 42))
            result.append(row([shift] + keys(123, [("F5", 63), ("F11", 87), ("F12", 88)]) + [.cap(Cap(label: "text", code: -1, weight: 123, glyph: "globe"))],
                keys(123, [("ins", 110), ("prt", 99), ("menu", 127), ("pgdn", 109)]) + [back]))
        }
        result.append(Row(items: [.cap(Cap(label: symbols ? "abc" : "sym", code: -3, weight: 163)), .cap(Cap(label: "ctrl", code: 29, weight: 123)), .cap(Cap(label: "alt", code: 56, weight: 123)),
            .cap(Cap(label: "super", code: 125, weight: 123)), .cap(Cap(label: "", code: 57, weight: 853)), .cap(Cap(label: ",", code: 51, weight: 123)), .cap(Cap(label: ".", code: 52, weight: 123)),
            .cap(Cap(label: "return", code: 28, weight: 163, glyph: "return"))]))
        return result
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if split && builtWidth != bounds.width && builtWidth >= 0 && !pressed.isEmpty { release() }
        builtWidth = bounds.width
        var top: CGFloat = 0, available = bounds.height
        let unit = bounds.width / Self.splitUnits
        var insetX: CGFloat, insetY: CGFloat
        if split {
            let wanted = unit * Self.splitRow * CGFloat(rows.count)
            let spare = max(0, bounds.height - wanted)
            top = spare * 0.45; available = bounds.height - spare
            insetX = unit * 9.5; insetY = unit * 14
        } else {
            insetX = 3.5; insetY = 3.5
        }
        let totalHeight = rows.reduce(0) { $0 + $1.height }
        var index = 0
        var y = top
        for row in rows {
            let height = available * row.height / totalHeight
            let totalWeight = row.items.reduce(CGFloat(0)) { sum, item in
                switch item { case .cap(let c): sum + c.weight; case .space(let w): sum + w; case .arrows: sum + 3 }
            }
            var x: CGFloat = 0
            for item in row.items {
                switch item {
                case .space(let w): x += bounds.width * w / totalWeight
                case .cap(let cap):
                    let w = bounds.width * cap.weight / totalWeight
                    let view = views[index].0; index += 1
                    view.insetX = insetX; view.insetY = insetY
                    view.frame = CGRect(x: x, y: y, width: w, height: height)
                    x += w
                case .arrows:
                    let w = bounds.width / totalWeight
                    let half = height / 2
                    let left = views[index].0, up = views[index + 1].0, down = views[index + 2].0, right = views[index + 3].0
                    index += 4
                    for v in [left, up, down, right] { v.insetX = insetX; v.insetY = insetY / 2 }
                    left.frame = CGRect(x: x, y: y + half, width: w, height: half)
                    up.frame = CGRect(x: x + w, y: y, width: w, height: half)
                    down.frame = CGRect(x: x + w, y: y + half, width: w, height: half)
                    right.frame = CGRect(x: x + 2 * w, y: y + half, width: w, height: half)
                    x += 3 * w
                }
            }
            y += height
        }
        if split {
            let rowHeight = available / CGFloat(rows.count)
            gapChanged(CGRect(x: 655 * unit, y: top, width: Self.splitGap * unit, height: rowHeight * CGFloat(rows.count - 1)))
        } else { gapChanged(nil) }
    }
}
