import UIKit

/// Stroke glyphs on a 24 unit grid, the same path data as the Android DeckIcon.
enum DeckIcon {
    private static let speaker = "M4 9.5h3l5-4v13l-5-4H4z "
    static let paths: [String: String] = [
        "plus": "M12 5v14 M5 12h14",
        "settings": "M4 7h9 M19 7h1 M4 17h1 M11 17h9 M16 4.5a2.5 2.5 0 1 0 0 5a2.5 2.5 0 0 0 0-5z M8 14.5a2.5 2.5 0 1 0 0 5a2.5 2.5 0 0 0 0-5z",
        "fullscreen": "M4 9V4h5 M20 9V4h-5 M4 15v5h5 M20 15v5h-5",
        "keyboard": "M3 6h18a1 1 0 0 1 1 1v10a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1V7a1 1 0 0 1 1-1z M6 10h.01 M10 10h.01 M14 10h.01 M18 10h.01 M7.5 14h9",
        "trackpad": "M4 5h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2z M2 14h20 M12 14v5",
        "mic": "M12 3a3 3 0 0 0-3 3v5a3 3 0 0 0 6 0V6a3 3 0 0 0-3-3z M6 11a6 6 0 0 0 12 0 M12 17v4",
        "volume": speaker + "M15.5 9a4 4 0 0 1 0 6 M18 6.5a7.5 7.5 0 0 1 0 11",
        "volume_down": speaker + "M16 12h5",
        "volume_up": speaker + "M16 12h5 M18.5 9.5v5",
        "mute": speaker + "M16 9.5l5 5 M21 9.5l-5 5",
        "display": "M4 4h16a1 1 0 0 1 1 1v10a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1z M8 20h8 M12 16v4",
        "overview": "M4 4h6v6H4z M14 4h6v6h-6z M4 14h6v6H4z M14 14h6v6h-6z",
        "search": "M11 4a7 7 0 1 0 0 14a7 7 0 0 0 0-14z M16 16l4.5 4.5",
        "previous": "M19 6v12l-9-6z M6 6v12",
        "play": "M8 5.5v13l10.5-6.5z",
        "next": "M5 6v12l9-6z M18 6v12",
        "brightness_down": "M12 9a3 3 0 1 0 0 6a3 3 0 0 0 0-6z M12 4.5v.5 M12 19v.5 M4.5 12H5 M19 12h.5 M6.7 6.7l.4.4 M16.9 16.9l.4.4 M6.7 17.3l.4-.4 M16.9 7.1l.4-.4",
        "brightness_up": "M12 8a4 4 0 1 0 0 8a4 4 0 0 0 0-8z M12 2v2 M12 20v2 M2 12h2 M20 12h2 M4.9 4.9l1.4 1.4 M17.7 17.7l1.4 1.4 M4.9 19.1l1.4-1.4 M17.7 6.3l1.4-1.4",
        "backspace": "M9 5h11a1 1 0 0 1 1 1v12a1 1 0 0 1-1 1H9l-6-7z M12 9.5l5 5 M17 9.5l-5 5",
        "shift": "M12 4l8 9h-4.5v6h-7v-6H4z",
        "return": "M20 5v7a3 3 0 0 1-3 3H5 M9 11l-4 4l4 4",
        "globe": "M12 3a9 9 0 1 0 0 18a9 9 0 0 0 0-18z M3 12h18 M12 3c3 3 3 15 0 18 M12 3c-3 3-3 15 0 18",
        "undo": "M9 14l-5-5l5-5 M4 9h10a6 6 0 0 1 0 12h-3",
        "copy": "M9 9h10a1 1 0 0 1 1 1v10a1 1 0 0 1-1 1H9a1 1 0 0 1-1-1V10a1 1 0 0 1 1-1z M5 15H4a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1h10a1 1 0 0 1 1 1v1",
        "paste": "M8 4H6a1 1 0 0 0-1 1v15a1 1 0 0 0 1 1h12a1 1 0 0 0 1-1V5a1 1 0 0 0-1-1h-2 M9 3h6v3H9z",
        "left": "M14.5 6.5l-5.5 5.5l5.5 5.5",
        "right": "M9.5 6.5l5.5 5.5l-5.5 5.5",
        "up": "M6.5 14.5l5.5-5.5l5.5 5.5",
        "down": "M6.5 9.5l5.5 5.5l5.5-5.5",
        "zoom": "M11 4a7 7 0 1 0 0 14a7 7 0 0 0 0-14z M16 16l4.5 4.5 M11 8.5v5 M8.5 11h5",
        "appearance": "M12 3a9 9 0 1 0 0 18a9 9 0 0 0 0-18z M12 3v18 M12 7.5h7.7 M12 12h9 M12 16.5h7.7",
        "check": "M5 12.5l4.5 4.5L19 7.5",
        "mouse": "M12 3a6 6 0 0 1 6 6v6a6 6 0 0 1-12 0V9a6 6 0 0 1 6-6z M12 7v3.5",
        "close": "M6.5 6.5l11 11 M17.5 6.5l-11 11",
        "sigil": "M12 2.5l8 9.5l-8 9.5l-8-9.5z M12 8l3.4 4l-3.4 4l-3.4-4z",
        "clipboard": "M8 4H6a1 1 0 0 0-1 1v15a1 1 0 0 0 1 1h12a1 1 0 0 0 1-1V5a1 1 0 0 0-1-1h-2 M9 3h6v3H9z M9 11h6 M9 15h4",
    ]
    private static let filled: Set<String> = ["play", "previous", "next"]
    private static var pathCache: [String: UIBezierPath] = [:]
    private static var imageCache: [String: UIImage] = [:]

    static func path(_ name: String) -> UIBezierPath {
        if let cached = pathCache[name] { return cached }
        let path = SVGPath.parse(paths[name] ?? paths["plus"]!)
        pathCache[name] = path
        return path
    }

    static func draw(_ name: String, in rect: CGRect, color: UIColor, context: CGContext) {
        let p = path(name).copy() as! UIBezierPath
        let scale = min(rect.width, rect.height) / 24
        p.apply(CGAffineTransform(translationX: rect.midX - 12 * scale, y: rect.midY - 12 * scale).scaledBy(x: scale, y: scale))
        p.lineCapStyle = .round; p.lineJoinStyle = .round
        color.set()
        if filled.contains(name) { p.lineWidth = 1.2 * scale; p.fill(); p.stroke() }
        else { p.lineWidth = 1.8 * scale; p.stroke() }
    }

    static func image(_ name: String, size: CGFloat = 20, color: UIColor) -> UIImage {
        let key = "\(name)|\(size)|\(color.rgba)"
        if let cached = imageCache[key] { return cached }
        let image = UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { ctx in
            draw(name, in: CGRect(x: 0, y: 0, width: size, height: size), color: color, context: ctx.cgContext)
        }.withRenderingMode(.alwaysOriginal)
        if imageCache.count > 400 { imageCache.removeAll() }
        imageCache[key] = image
        return image
    }
}

/// Minimal SVG path parser for the glyph data above: M L H V C A Z, absolute and relative.
/// Arcs are circular (rx == ry, no rotation) in this data.
enum SVGPath {
    static func parse(_ d: String) -> UIBezierPath {
        let path = UIBezierPath()
        var tokens = tokenize(d)[...]
        var command: Character = "M"
        var current = CGPoint.zero, start = CGPoint.zero
        func number() -> CGFloat { if case .number(let v) = tokens.first { tokens.removeFirst(); return v }; return 0 }
        func flag() -> Bool { number() != 0 }
        while let token = tokens.first {
            if case .command(let c) = token { command = c; tokens.removeFirst() }
            let relative = command.isLowercase
            let base = relative ? current : .zero
            switch command.uppercased().first! {
            case "M":
                let p = CGPoint(x: base.x + number(), y: base.y + number())
                path.move(to: p); current = p; start = p
                command = relative ? "l" : "L"
            case "L":
                let p = CGPoint(x: base.x + number(), y: base.y + number())
                path.addLine(to: p); current = p
            case "H":
                let x = (relative ? current.x : 0) + number()
                current = CGPoint(x: x, y: current.y); path.addLine(to: current)
            case "V":
                let y = (relative ? current.y : 0) + number()
                current = CGPoint(x: current.x, y: y); path.addLine(to: current)
            case "C":
                let c1 = CGPoint(x: base.x + number(), y: base.y + number())
                let c2 = CGPoint(x: base.x + number(), y: base.y + number())
                let p = CGPoint(x: base.x + number(), y: base.y + number())
                path.addCurve(to: p, controlPoint1: c1, controlPoint2: c2); current = p
            case "A":
                var r = number(); _ = number(); _ = number()
                let large = flag(), sweep = flag()
                let p = CGPoint(x: base.x + number(), y: base.y + number())
                let mx = (current.x - p.x) / 2, my = (current.y - p.y) / 2
                let d2 = mx * mx + my * my
                if d2 == 0 { break }
                r = max(r, sqrt(d2))
                let factor = sqrt(max(0, (r * r - d2) / d2)) * (large != sweep ? 1 : -1)
                let center = CGPoint(x: factor * my + (current.x + p.x) / 2, y: -factor * mx + (current.y + p.y) / 2)
                let a1 = atan2(current.y - center.y, current.x - center.x), a2 = atan2(p.y - center.y, p.x - center.x)
                path.addArc(withCenter: center, radius: r, startAngle: a1, endAngle: a2, clockwise: sweep)
                current = p
            case "Z":
                path.close(); current = start
                if case .number = tokens.first { tokens.removeFirst() }
            default:
                tokens.removeFirst()
            }
        }
        return path
    }

    private enum Token { case command(Character), number(CGFloat) }
    private static func tokenize(_ d: String) -> [Token] {
        var tokens: [Token] = []
        var buffer = ""
        func flush() { if !buffer.isEmpty, let v = Double(buffer) { tokens.append(.number(CGFloat(v))) }; buffer = "" }
        for ch in d {
            if ch.isLetter { flush(); tokens.append(.command(ch)) }
            else if ch == "-" { flush(); buffer = "-" }
            else if ch == "." { if buffer.contains(".") { flush() }; buffer.append(ch) }
            else if ch.isNumber { buffer.append(ch) }
            else { flush() }
        }
        flush()
        return tokens
    }
}
