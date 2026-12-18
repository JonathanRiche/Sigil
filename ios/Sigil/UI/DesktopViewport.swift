import UIKit

/// Persistent video/cursor parent (DesktopViewport.kt). Fit/Fill, zoom and pan are local
/// transforms and never change host modes. Video and cursor share one picture view, so UIKit's own
/// transform of touch locations into that view keeps taps and the drawn cursor on the same point.
///
/// Finger gestures: tap clicks (after the double-tap window), double tap zooms, a hold
/// right-clicks, two fingers pinch-zoom / scroll (or pan an overflowing picture) / tap to
/// right-click, three fingers swipe sideways between workspaces. A mouse or trackpad on iPad moves
/// the pointer absolutely, clicks with its real buttons and scrolls; it never becomes taps or pinches.
final class DesktopViewport: UIView, UIPointerInteractionDelegate, UIGestureRecognizerDelegate {
    let picture = UIView()
    let video = VideoView()
    let cursor = CursorOverlay()
    private let feedback = FeedbackLayer()
    private(set) var geometry: SessionState.Geometry?
    private(set) var zoom: CGFloat = 1
    private(set) var fill = false
    private var base = ViewFit.Box(left: 0, top: 0, width: 0, height: 0)
    private var panX: CGFloat = 0, panY: CGFloat = 0, slide: CGFloat = 0
    private var animation: CADisplayLink?
    private var animationStep: ((CGFloat) -> Void)?
    private var animationStart: CFTimeInterval = 0, animationDuration: CFTimeInterval = 0.22

    // Callbacks to the session controller. Points are picture-local.
    var ready: () -> Bool = { false }
    var tap: (CGPoint) -> Void = { _ in }
    var secondary: (CGPoint) -> Void = { _ in }
    var scroll: (CGPoint, Int, Double, Bool) -> Void = { _, _, _, _ in }
    var workspace: (Int) -> Bool = { _ in false }
    var cancelInput: () -> Void = {}
    var mouseMove: (CGPoint) -> Void = { _ in }
    var mouseButtons: (Int) -> Void = { _ in }
    var wheel: (Double, Double, Bool) -> Void = { _, _, _ in }

    // Finger tracking.
    private var touches: [UITouch] = []
    private var multi = false, three = false
    private var downPoint = CGPoint.zero, downTime: TimeInterval = 0, moved = false
    private var longPressItem: DispatchWorkItem?, singleTapItem: DispatchWorkItem?
    private var lastTapTime: TimeInterval = 0, lastTapPoint = CGPoint.zero
    private var longFired = false
    private let two = TwoFingerGesture(scrollSlop: 8)
    private var anchor = CGPoint.zero
    private var scrolled = 0
    private var threeStart = CGPoint.zero, threeEnd = CGPoint.zero
    private var mouseTouches = Set<UITouch>()
    private var scrollPan: UIPanGestureRecognizer!
    private var lastScroll = CGPoint.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        layer.cornerRadius = 18
        layer.cornerCurve = .continuous
        isMultipleTouchEnabled = true
        picture.isUserInteractionEnabled = false
        picture.addSubview(video)
        picture.addSubview(cursor)
        addSubview(picture)
        feedback.isUserInteractionEnabled = false
        addSubview(feedback)
        feedback.owner = self
        addInteraction(UIPointerInteraction(delegate: self))
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        addGestureRecognizer(hover)
        scrollPan = UIPanGestureRecognizer(target: self, action: #selector(scrolledPointer(_:)))
        scrollPan.allowedScrollTypesMask = .all
        scrollPan.allowedTouchTypes = []
        scrollPan.delegate = self
        addGestureRecognizer(scrollPan)
        isAccessibilityElement = true
        accessibilityLabel = "Remote desktop"
        accessibilityHint = "Tap to click, hold to right click, two fingers to scroll or zoom"
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Geometry

    func fit(_ geometry: SessionState.Geometry) {
        self.geometry = geometry
        cursor.geometry = geometry
        layoutPicture()
    }
    func setFill(_ on: Bool) {
        guard fill != on else { return }
        fill = on; stopAnimation(); zoom = 1; panX = 0; panY = 0
        layoutPicture()
    }
    func reset() { stopAnimation(); slide = 0; zoom = 1; panX = 0; panY = 0; applyTransform() }
    func clearPicture() { geometry = nil; cursor.reset(); video.displayLayer.flushAndRemoveImage(); layoutPicture() }

    override func layoutSubviews() {
        super.layoutSubviews()
        feedback.frame = bounds
        layoutPicture()
    }

    private func layoutPicture() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let viewW = Double(geometry?.viewWidth ?? 16), viewH = Double(geometry?.viewHeight ?? 9)
        let next = ViewFit.base(paneWidth: Double(bounds.width), paneHeight: Double(bounds.height), viewWidth: viewW, viewHeight: viewH, fill: fill)
        if base.width > 0, base.height > 0, next != base {
            let fx = panX / (CGFloat(base.width) * zoom), fy = panY / (CGFloat(base.height) * zoom)
            panX = fx * CGFloat(next.width) * zoom; panY = fy * CGFloat(next.height) * zoom
        }
        base = next
        picture.transform = .identity
        picture.frame = CGRect(x: next.left, y: next.top, width: next.width, height: next.height)
        video.frame = picture.bounds
        cursor.frame = picture.bounds
        applyTransform()
    }

    var canPan: Bool { base.width > 0 && ViewFit.overflows(base, zoom: Double(zoom), paneWidth: Double(bounds.width), paneHeight: Double(bounds.height)) }

    private func applyTransform() {
        panX = CGFloat(ViewFit.clampPan(Double(panX), base.width, Double(zoom), Double(bounds.width)))
        panY = CGFloat(ViewFit.clampPan(Double(panY), base.height, Double(zoom), Double(bounds.height)))
        picture.transform = CGAffineTransform(translationX: panX + slide, y: panY).scaledBy(x: zoom, y: zoom)
        feedback.setNeedsDisplay()
    }

    /// Pinch from the trackpad deck: factor and pan in points.
    func transform(factor: CGFloat, dx: CGFloat, dy: CGFloat) {
        guard ready() else { return }
        setZoom(min(max(zoom * factor, 1), 3), focus: CGPoint(x: base.width / 2, y: base.height / 2), smooth: false)
        panX += dx; panY += dy; applyTransform()
    }
    /// Step the local zoom from a deck button: base, 1.6x, 2.4x, then back.
    func toggleZoom() {
        guard ready() else { return }
        setZoom(zoom < 1.3 ? 1.6 : zoom < 2 ? 2.4 : 1, focus: CGPoint(x: base.width / 2, y: base.height / 2), smooth: true)
    }

    private func setZoom(_ target: CGFloat, focus: CGPoint, smooth: Bool) {
        stopAnimation()
        let initial = zoom, startX = panX, startY = panY
        let recentre = target == 1 && !fill
        let endX = recentre ? 0 : panX + (focus.x - CGFloat(base.width) / 2) * (zoom - target)
        let endY = recentre ? 0 : panY + (focus.y - CGFloat(base.height) / 2) * (zoom - target)
        if !smooth { zoom = target; panX = endX; panY = endY; applyTransform(); return }
        animate(duration: 0.22) { [weak self] f in
            guard let self else { return }
            self.zoom = initial + (target - initial) * f; self.panX = startX + (endX - startX) * f; self.panY = startY + (endY - startY) * f
            self.applyTransform()
        }
    }

    private func animate(duration: CFTimeInterval, step: @escaping (CGFloat) -> Void) {
        stopAnimation()
        animationStep = step; animationDuration = duration; animationStart = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        animation = link
    }
    @objc private func tick() {
        let t = min(1, (CACurrentMediaTime() - animationStart) / animationDuration)
        let eased = CGFloat(1 - pow(1 - t, 3))
        animationStep?(eased)
        if t >= 1 { stopAnimation() }
    }
    private func stopAnimation() { animation?.invalidate(); animation = nil; animationStep = nil }

    private func local(_ touch: UITouch) -> CGPoint { touch.location(in: picture) }
    private func pane(_ point: CGPoint) -> CGPoint { picture.convert(point, to: self) }

    // MARK: Finger input

    override func touchesBegan(_ set: Set<UITouch>, with event: UIEvent?) {
        for touch in set {
            if touch.type == .indirectPointer { mouseTouches.insert(touch); continue }
            touches.append(touch)
        }
        if set.contains(where: { $0.type == .indirectPointer }), let event { pointer(event, set.first { $0.type == .indirectPointer }!) }
        guard ready() else { return }
        let fingers = touches.filter { set.contains($0) }
        guard !fingers.isEmpty else { return }
        if touches.count == fingers.count && fingers.count >= 1 && !multi {
            // First finger(s) of a sequence.
            multi = false; three = false; scrolled = 0; moved = false; longFired = false
            two.reset(Int64(fingers[0].timestamp * 1000))
            downPoint = fingers[0].location(in: self); downTime = fingers[0].timestamp
            if fingers.count == 1 {
                longPressItem?.cancel()
                let point = local(fingers[0])
                let item = DispatchWorkItem { [weak self] in
                    guard let self, self.ready(), !self.multi, !self.moved, self.touches.count == 1 else { return }
                    self.longFired = true; self.rightClick(point, haptic: .medium)
                }
                longPressItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
            }
        }
        if touches.count >= 2 {
            if !multi { cancelInput(); longPressItem?.cancel(); singleTapItem?.cancel(); singleTapItem = nil }
            multi = true
        }
        if touches.count >= 3 && !three {
            three = true; endScroll()
            threeStart = centroid(); threeEnd = threeStart
            return
        }
        if multi && !three && touches.count == 2 {
            endScroll()
            let a = touches[0].location(in: self), b = touches[1].location(in: self)
            two.start(a.x, a.y, b.x, b.y)
            let la = local(touches[0]), lb = local(touches[1])
            anchor = CGPoint(x: (la.x + lb.x) / 2, y: (la.y + lb.y) / 2)
        }
    }

    override func touchesMoved(_ set: Set<UITouch>, with event: UIEvent?) {
        if let event, let mouse = set.first(where: { $0.type == .indirectPointer }) { pointer(event, mouse) }
        guard ready() else { return }
        if three { threeEnd = centroid(); return }
        if !multi, let finger = touches.first, set.contains(finger) {
            let p = finger.location(in: self)
            if hypot(p.x - downPoint.x, p.y - downPoint.y) > 10 { moved = true; longPressItem?.cancel() }
            return
        }
        guard multi, touches.count == 2 else { return }
        let a = touches[0].location(in: self), b = touches[1].location(in: self)
        let step = two.move(a.x, a.y, b.x, b.y)
        switch step.kind {
        case .zoom:
            if step.scale != 1 {
                let la = local(touches[0]), lb = local(touches[1])
                setZoom(min(max(zoom * CGFloat(step.scale), 1), 3), focus: CGPoint(x: (la.x + lb.x) / 2, y: (la.y + lb.y) / 2), smooth: false)
            }
            if canPan && (step.dx != 0 || step.dy != 0) { panX += step.dx; panY += step.dy; applyTransform() }
        case .scroll:
            if canPan { panX += step.dx; panY += step.dy; applyTransform() }
            else {
                if step.scrollY != 0 { scroll(anchor, 0, TwoFingerGesture.axisValue(step.scrollY), false); scrolled |= 1 }
                if step.scrollX != 0 { scroll(anchor, 1, TwoFingerGesture.axisValue(step.scrollX), false); scrolled |= 2 }
            }
        case .undecided: break
        }
    }

    override func touchesEnded(_ set: Set<UITouch>, with event: UIEvent?) { finish(set, event: event, cancelled: false) }
    override func touchesCancelled(_ set: Set<UITouch>, with event: UIEvent?) { finish(set, event: event, cancelled: true) }

    private func finish(_ set: Set<UITouch>, event: UIEvent?, cancelled: Bool) {
        let mice = set.filter { $0.type == .indirectPointer }
        if !mice.isEmpty {
            mouseTouches.subtract(mice)
            if mouseTouches.isEmpty { mouseButtons(0) } else if let event, let any = mouseTouches.first { pointer(event, any) }
        }
        let lifted = touches.filter { set.contains($0) }
        guard !lifted.isEmpty else { return }
        let wasCount = touches.count
        touches.removeAll { set.contains($0) }
        guard ready() else { resetFingers(); return }
        if cancelled { endScroll(); cancelInput(); resetFingers(); return }
        if three {
            if wasCount == 3 {
                let dx = threeEnd.x - threeStart.x, dy = threeEnd.y - threeStart.y
                if abs(dx) > 70 && abs(dx) > abs(dy) * 1.5 {
                    let direction = dx < 0 ? 1 : -1
                    if workspace(direction) {
                        animate(duration: 0.23) { [weak self] f in
                            guard let self else { return }
                            self.slide = CGFloat(direction) * 24 * sin(f * .pi); self.applyTransform()
                        }
                    }
                }
            }
            if touches.isEmpty { resetFingers() }
            return
        }
        if multi {
            endScroll()
            if touches.count == 2 {
                let a = touches[0].location(in: self), b = touches[1].location(in: self)
                two.start(a.x, a.y, b.x, b.y)
            }
            if touches.isEmpty {
                if two.tap(Int64(lifted[0].timestamp * 1000)) { rightClick(anchor, haptic: .light) }
                resetFingers()
            }
            return
        }
        // One finger lifted.
        longPressItem?.cancel()
        defer { resetFingers() }
        guard !moved, !longFired, let touch = lifted.first else { return }
        let point = local(touch)
        let now = touch.timestamp
        if now - lastTapTime < 0.3 && hypot(touch.location(in: self).x - lastTapPoint.x, touch.location(in: self).y - lastTapPoint.y) < 40 {
            singleTapItem?.cancel(); singleTapItem = nil; lastTapTime = 0
            setZoom(zoom > 1.1 ? 1 : 2, focus: point, smooth: true)
            return
        }
        lastTapTime = now; lastTapPoint = touch.location(in: self)
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.ready() else { return }
            self.tap(point); self.pulse(at: self.pane(point)); Haptics.tap(.light)
        }
        singleTapItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    private func resetFingers() {
        if touches.isEmpty { multi = false; three = false; scrolled = 0 }
    }

    private func centroid() -> CGPoint {
        guard !touches.isEmpty else { return .zero }
        var x: CGFloat = 0, y: CGFloat = 0
        for t in touches { let p = t.location(in: self); x += p.x; y += p.y }
        return CGPoint(x: x / CGFloat(touches.count), y: y / CGFloat(touches.count))
    }
    private func endScroll() {
        if scrolled & 1 != 0 { scroll(anchor, 0, 0, true) }
        if scrolled & 2 != 0 { scroll(anchor, 1, 0, true) }
        scrolled = 0
    }
    private func rightClick(_ point: CGPoint, haptic: UIImpactFeedbackGenerator.FeedbackStyle) {
        secondary(point); pulse(at: pane(point)); Haptics.tap(haptic)
    }
    private func pulse(at point: CGPoint) { feedback.pulse(at: point) }

    // MARK: Mouse and trackpad (iPad pointer)

    private func pointer(_ event: UIEvent, _ touch: UITouch) {
        guard ready() else { return }
        mouseMove(touch.location(in: picture))
        var mask = 0
        let buttons = event.buttonMask
        if buttons.contains(.primary) { mask |= 1 }
        if buttons.contains(.secondary) { mask |= 2 }
        if buttons.rawValue & 4 != 0 { mask |= 4 }
        // A trackpad click arrives with an empty mask; it is a primary press.
        if mask == 0 && touch.phase != .ended && touch.phase != .cancelled { mask = 1 }
        mouseButtons(mask)
    }

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        guard ready(), recognizer.state == .began || recognizer.state == .changed else { return }
        mouseMove(recognizer.location(in: picture))
    }

    @objc private func scrolledPointer(_ recognizer: UIPanGestureRecognizer) {
        guard ready() else { return }
        let t = recognizer.translation(in: self)
        switch recognizer.state {
        case .began: lastScroll = .zero; mouseMove(recognizer.location(in: picture))
        case .changed:
            let dx = t.x - lastScroll.x, dy = t.y - lastScroll.y
            lastScroll = t
            // Content follows the fingers (the platform's scroll direction), as Android touchpads do.
            wheel(Double(-dy), Double(-dx), false)
        default: wheel(0, 0, true)
        }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        // Over a live desktop the host cursor is the pointer; a second local one would trail it.
        ready() ? UIPointerStyle.hidden() : nil
    }

    // MARK: Tap feedback and minimap

    final class FeedbackLayer: UIView {
        weak var owner: DesktopViewport?
        private var center0 = CGPoint.zero
        private var progress: CGFloat = 1
        private var link: CADisplayLink?
        private var start: CFTimeInterval = 0
        override init(frame: CGRect) { super.init(frame: frame); isOpaque = false; backgroundColor = .clear; contentMode = .redraw }
        required init?(coder: NSCoder) { fatalError() }
        func pulse(at point: CGPoint) {
            center0 = point; progress = 0; start = CACurrentMediaTime()
            link?.invalidate()
            let l = CADisplayLink(target: self, selector: #selector(step)); l.add(to: .main, forMode: .common); link = l
        }
        @objc private func step() {
            progress = min(1, CGFloat((CACurrentMediaTime() - start) / 0.28))
            setNeedsDisplay()
            if progress >= 1 { link?.invalidate(); link = nil }
        }
        override func draw(_ rect: CGRect) {
            guard let owner else { return }
            owner.drawMinimap()
            if progress < 1 {
                let path = UIBezierPath(arcCenter: center0, radius: 9 + 18 * progress, startAngle: 0, endAngle: .pi * 2, clockwise: true)
                UIColor.white.withAlphaComponent((1 - progress) * 0.86).setStroke(); path.lineWidth = 1; path.stroke()
            }
        }
    }

    /// While part of the desktop is out of view, a corner map shows which part is in view.
    fileprivate func drawMinimap() {
        guard canPan, base.width > 0, base.height > 0 else { return }
        let w: CGFloat = 96, h = w * CGFloat(base.height / base.width), left: CGFloat = 12, top = bounds.height - h - 12, r: CGFloat = 6
        let frame = CGRect(x: left, y: top, width: w, height: h)
        UIColor(argb: 0xb3101012).setFill(); UIBezierPath(roundedRect: frame, cornerRadius: r).fill()
        UIColor(argb: 0x66ffffff).setStroke(); let border = UIBezierPath(roundedRect: frame, cornerRadius: r); border.lineWidth = 1; border.stroke()
        let bw = base.width, bh = base.height
        func clampX(_ v: Double) -> CGFloat { CGFloat(min(max(v, 0), bw)) }
        func clampY(_ v: Double) -> CGFloat { CGFloat(min(max(v, 0), bh)) }
        let x0 = clampX(ViewFit.toLocal(0, paneSize: Double(bounds.width), baseSize: bw, zoom: Double(zoom), pan: Double(panX)))
        let x1 = clampX(ViewFit.toLocal(Double(bounds.width), paneSize: Double(bounds.width), baseSize: bw, zoom: Double(zoom), pan: Double(panX)))
        let y0 = clampY(ViewFit.toLocal(0, paneSize: Double(bounds.height), baseSize: bh, zoom: Double(zoom), pan: Double(panY)))
        let y1 = clampY(ViewFit.toLocal(Double(bounds.height), paneSize: Double(bounds.height), baseSize: bh, zoom: Double(zoom), pan: Double(panY)))
        let sx = w / CGFloat(bw), sy = h / CGFloat(bh)
        let view = CGRect(x: left + x0 * sx, y: top + y0 * sy, width: (x1 - x0) * sx, height: (y1 - y0) * sy)
        UIColor(argb: 0x552fc6c8).setFill(); UIBezierPath(roundedRect: view, cornerRadius: r / 2).fill()
        Palette.accent.setStroke(); let outline = UIBezierPath(roundedRect: view, cornerRadius: r / 2); outline.lineWidth = 1.5; outline.stroke()
    }
}
