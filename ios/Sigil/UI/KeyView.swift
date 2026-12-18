import UIKit

/// One deck control: a sculpted keycap, a flat rail capsule or an accent key (KeyView/KeyDrawable).
/// The view may be larger than the key it draws (insets), so gaps between keys belong to the nearer key.
final class KeyView: UIControl {
    enum Kind { case key, rail, accent }
    let kind: Kind
    var theme: DeckTheme { didSet { setNeedsDisplay() } }
    var label = "" { didSet { if label != oldValue { setNeedsDisplay(); accessibilityLabel = accessibilityLabel ?? label } } }
    var icon: String? { didSet { setNeedsDisplay() } }
    var textSize: CGFloat = 16 { didSet { setNeedsDisplay() } }
    var vertical = false { didSet { setNeedsDisplay() } }
    var hint = "" { didSet { setNeedsDisplay() } }
    var muted = false { didSet { setNeedsDisplay() } }
    var lit = false { didSet { if lit != oldValue { setNeedsDisplay() } } }
    var fill: UIColor? { didSet { setNeedsDisplay() } }
    var radius: CGFloat = 10 { didSet { setNeedsDisplay() } }
    var insetX: CGFloat = 0 { didSet { setNeedsDisplay() } }
    var insetY: CGFloat = 0 { didSet { setNeedsDisplay() } }
    /// Raw touch callbacks for keyboard keys (down, then up with whether it ended inside).
    var touchDown: (() -> Void)?
    var touchUp: ((Bool) -> Void)?
    /// Plain activation for rail and accent controls.
    var action: (() -> Void)?
    var longAction: (() -> Void)?
    private var longTimer: Timer?
    private var longFired = false

    var down = false { didSet { if down != oldValue { setNeedsDisplay() } } }
    override var isEnabled: Bool { didSet { setNeedsDisplay() } }

    init(kind: Kind, theme: DeckTheme) {
        self.kind = kind; self.theme = theme
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .button
        if kind != .key { radius = 100 }
    }
    required init?(coder: NSCoder) { fatalError() }

    private var raised: Bool { kind == .key || kind == .accent }
    private var depth: CGFloat { raised ? 2 : 0 }
    private var fillColor: UIColor { fill ?? theme.accent }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isEnabled else { return }
        down = true; longFired = false
        touchDown?()
        if longAction != nil {
            longTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                guard let self, self.down else { return }
                self.longFired = true; Haptics.tap(.medium); self.longAction?()
            }
        }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard down else { return }
        down = false; longTimer?.invalidate()
        let inside = touches.first.map { bounds.insetBy(dx: -8, dy: -8).contains($0.location(in: self)) } ?? false
        touchUp?(inside)
        if inside && !longFired, let action { Haptics.tap(.light); action() }
        sendActions(for: inside ? .touchUpInside : .touchUpOutside)
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard down else { return }
        down = false; longTimer?.invalidate()
        touchUp?(false)
    }
    override func accessibilityActivate() -> Bool {
        if let action { action(); return true }
        touchDown?(); touchUp?(true); return true
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let b = bounds.insetBy(dx: insetX, dy: insetY)
        guard b.width > 0, b.height > 0 else { return }
        let r = kind == .key ? min(radius, b.height * 0.28, b.width / 2) : min(radius, b.height / 2, b.width / 2)
        if kind == .rail {
            (down || lit ? theme.railDown : theme.rail).setFill()
            UIBezierPath(roundedRect: b, cornerRadius: r).fill()
        } else {
            let travel = down ? depth * 0.6 : 0
            (kind == .accent ? fillColor.darkened(0.72) : theme.keyEdge).setFill()
            UIBezierPath(roundedRect: CGRect(x: b.minX, y: b.minY + depth, width: b.width, height: b.height - depth), cornerRadius: r).fill()
            let face = CGRect(x: b.minX, y: b.minY + travel, width: b.width, height: b.height - depth)
            let facePath = UIBezierPath(roundedRect: face, cornerRadius: r)
            if down {
                (kind == .accent ? fillColor.darkened(0.72) : theme.keyDown).setFill(); facePath.fill()
            } else {
                ctx.saveGState(); facePath.addClip()
                let top = kind == .accent ? fillColor.lightened(0.1) : theme.keyTop
                let bottom = kind == .accent ? fillColor : theme.keyBottom
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [top.cgColor, bottom.cgColor] as CFArray, locations: [0, 1]) {
                    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: face.minY), end: CGPoint(x: 0, y: face.maxY), options: [])
                }
                ctx.restoreGState()
            }
            if lit || !down {
                let width: CGFloat = lit ? 1.5 : 0.5
                (lit ? theme.accent : (kind == .accent ? UIColor(argb: 0x33ffffff) : theme.keyShine)).setStroke()
                let stroke = UIBezierPath(roundedRect: face.insetBy(dx: width / 2, dy: width / 2), cornerRadius: max(0, r - width / 2))
                stroke.lineWidth = width; stroke.stroke()
            }
        }
        // Content.
        let color: UIColor
        if kind == .accent { color = fill == nil || fill == theme.accent ? theme.onAccent : .white }
        else if lit { color = kind == .rail ? theme.label : theme.accent }
        else if kind == .rail { color = theme.railIcon }
        else if muted { color = theme.dim }
        else { color = theme.label }
        let alpha: CGFloat = isEnabled ? 1 : 0.38
        let travel = down && raised ? depth * 0.6 : 0
        if !hint.isEmpty {
            let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: theme.dim.withAlphaComponent(isEnabled ? 0.9 : 0.35)]
            let size = (hint as NSString).size(withAttributes: attributes)
            (hint as NSString).draw(at: CGPoint(x: b.maxX - 8 - size.width, y: b.minY + travel + 4), withAttributes: attributes)
        }
        let cx = b.midX, cy = b.minY + (b.height - depth) / 2 + travel
        let length = vertical ? b.height : b.width
        let glyphSize: CGFloat = icon == nil ? 0 : min(20, min(b.width, b.height) - 6)
        let gap: CGFloat = icon != nil && !label.isEmpty ? 6 : 0
        var font = UIFont.systemFont(ofSize: textSize, weight: kind == .key ? .regular : .medium)
        var textWidth: CGFloat = label.isEmpty ? 0 : (label as NSString).size(withAttributes: [.font: font]).width
        let room = length - 8 - glyphSize - gap
        if textWidth > room && textWidth > 0 {
            font = font.withSize(max(7, textSize * room / textWidth))
            textWidth = (label as NSString).size(withAttributes: [.font: font]).width
        }
        let total = glyphSize + gap + textWidth
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color.withAlphaComponent(alpha)]
        let textHeight = font.lineHeight
        if vertical {
            let bottom = cy + total / 2
            if let icon { DeckIcon.draw(icon, in: CGRect(x: cx - glyphSize / 2, y: bottom - glyphSize, width: glyphSize, height: glyphSize), color: color.withAlphaComponent(alpha), context: ctx) }
            if !label.isEmpty {
                let middle = bottom - glyphSize - gap - textWidth / 2
                ctx.saveGState(); ctx.translateBy(x: cx, y: middle); ctx.rotate(by: -.pi / 2)
                (label as NSString).draw(at: CGPoint(x: -textWidth / 2, y: -textHeight / 2), withAttributes: attributes)
                ctx.restoreGState()
            }
        } else {
            var x = cx - total / 2
            if let icon { DeckIcon.draw(icon, in: CGRect(x: x, y: cy - glyphSize / 2, width: glyphSize, height: glyphSize), color: color.withAlphaComponent(alpha), context: ctx); x += glyphSize + gap }
            if !label.isEmpty { (label as NSString).draw(at: CGPoint(x: x, y: cy - textHeight / 2), withAttributes: attributes) }
        }
    }
}

enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)
    static func tap(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        switch style { case .medium, .heavy: medium.impactOccurred(); case .rigid: rigid.impactOccurred(); default: light.impactOccurred() }
    }
    /// Typing feedback at the saved level 0 (off) ... 3 (strong).
    static func key(level: Int) {
        guard level > 0 else { return }
        let intensity: [CGFloat] = [0, 0.35, 0.65, 1]
        rigid.impactOccurred(intensity: intensity[min(level, 3)])
    }
}
