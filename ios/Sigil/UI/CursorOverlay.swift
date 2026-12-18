import UIKit

/// Host cursor at the server-reported position, with a standard arrow when the host omits its
/// image (RemoteCursorOverlay.kt). Lives inside the picture view, in picture-local points.
///
/// The cursor is one small CALayer that is moved, never a full-view redraw per position event.
/// Local pointer input moves it at once (`predict`); host positions that arrive while local
/// input is recent are held back (they are older than the local position on a slow link) and
/// the newest host position is applied once input pauses, or as soon as the host agrees.
final class CursorOverlay: UIView {
    private var image: CGImage?
    private var shapeId: UInt32?
    private var hotX = 0, hotY = 0
    private var logicalPerPixel = 1.0
    private var positionId: UInt32?
    private var cursorX = 0.0, cursorY = 0.0
    private var shown = false
    private var hostX = 0.0, hostY = 0.0
    private var predictedUntil = 0.0
    private var settle: DispatchWorkItem?
    private let cursorLayer = CALayer()
    private var layerImage: CGImage?
    /// How long host positions are held back after local pointer input.
    static let predictionHold = 0.4
    var geometry: SessionState.Geometry? { didSet { layoutCursor() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false; backgroundColor = .clear; isUserInteractionEnabled = false
        isAccessibilityElement = false
        clipsToBounds = true
        cursorLayer.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "hidden": NSNull(), "frame": NSNull()]
        cursorLayer.magnificationFilter = .linear
        cursorLayer.isHidden = true
        layer.addSublayer(cursorLayer)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() { super.layoutSubviews(); layoutCursor() }

    func reset() {
        image = nil; shapeId = nil; positionId = nil; shown = false; geometry = nil
        predictedUntil = 0; settle?.cancel(); settle = nil
        layoutCursor()
    }
    func shape(id: UInt32, image: CGImage?, hotX: Int, hotY: Int, logicalPerPixel: Double) {
        self.image = image; shapeId = id; self.hotX = hotX; self.hotY = hotY; self.logicalPerPixel = logicalPerPixel
        layoutCursor()
    }
    func position(id: UInt32, x: Double, y: Double, visible: Bool) {
        positionId = id; shown = visible; hostX = x; hostY = y
        let now = CACurrentMediaTime()
        if now < predictedUntil {
            // The host caught up with the local position: stop holding back.
            if abs(x - cursorX) < 1 && abs(y - cursorY) < 1 { predictedUntil = 0; settle?.cancel(); settle = nil } else { layoutCursor(); return }
        }
        cursorX = x; cursorY = y
        layoutCursor()
    }
    /// Local pointer input moved the remote pointer to (x, y) logical units.
    func predict(x: Double, y: Double) {
        cursorX = x; cursorY = y
        predictedUntil = CACurrentMediaTime() + Self.predictionHold
        settle?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.predictedUntil = 0; self.settle = nil
            self.cursorX = self.hostX; self.cursorY = self.hostY
            self.layoutCursor()
        }
        settle = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.predictionHold, execute: item)
        layoutCursor()
    }

    private func layoutCursor() {
        guard let g = geometry, shown, bounds.width > 0, g.logicalWidth > 0, g.logicalHeight > 0 else { cursorLayer.isHidden = true; return }
        let sx = Double(bounds.width) / g.logicalWidth, sy = Double(bounds.height) / g.logicalHeight
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let image, shapeId == positionId {
            let px = logicalPerPixel * sx, py = logicalPerPixel * sy
            if layerImage !== image { cursorLayer.contents = image; layerImage = image }
            cursorLayer.frame = CGRect(x: cursorX * sx - Double(hotX) * px, y: cursorY * sy - Double(hotY) * py,
                                       width: Double(image.width) * px, height: Double(image.height) * py)
        } else {
            // Position is authoritative; only the missing shape is substituted.
            let arrow = Self.arrow
            if layerImage !== arrow { cursorLayer.contents = arrow; layerImage = arrow }
            cursorLayer.frame = CGRect(x: cursorX * sx - 1, y: cursorY * sy - 1, width: 22, height: 26)
        }
        cursorLayer.contentsScale = window?.screen.scale ?? UIScreen.main.scale
        cursorLayer.isHidden = false
        CATransaction.commit()
    }

    private static let arrow: CGImage? = {
        let size: CGFloat = 20
        let format = UIGraphicsImageRendererFormat(); format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: 22, height: 26), format: format).image { _ in
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 1, y: 1)); path.addLine(to: CGPoint(x: 1, y: 1 + size)); path.addLine(to: CGPoint(x: 1 + size * 0.25, y: 1 + size * 0.74))
            path.addLine(to: CGPoint(x: 1 + size * 0.43, y: 1 + size * 1.08)); path.addLine(to: CGPoint(x: 1 + size * 0.6, y: 1 + size))
            path.addLine(to: CGPoint(x: 1 + size * 0.42, y: 1 + size * 0.67)); path.addLine(to: CGPoint(x: 1 + size * 0.78, y: 1 + size * 0.67)); path.close()
            UIColor.white.setFill(); path.fill()
            path.lineWidth = 1; path.lineJoinStyle = .round; UIColor.black.setStroke(); path.stroke()
        }.cgImage
    }()

    /// Event 9 payload to an image: premultiplied BGRA8888 rows, as Wayland delivers them.
    static func makeImage(_ bytes: [UInt8], offset: Int, width: Int, height: Int) -> CGImage? {
        var opaque = false
        var i = offset + 3
        while i < bytes.count { if bytes[i] != 0 { opaque = true; break }; i += 4 }
        guard opaque else { return nil }
        let data = Data(bytes[offset..<(offset + width * height * 4)]) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
