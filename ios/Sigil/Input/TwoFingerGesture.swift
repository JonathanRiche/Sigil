import Foundation

/// One two-finger touch sequence, decided once like a laptop trackpad (port of TouchGestures.kt):
/// both fingers travelling together scroll; the distance between them clearly changing zooms;
/// both resting briefly and lifting is a tap (right click). The decision is locked until every
/// finger lifts. Positions are points in one fixed space, times are milliseconds.
final class TwoFingerGesture {
    enum Kind { case undecided, scroll, zoom }
    struct Step { let kind: Kind; let dx, dy, scale, scrollX, scrollY: Double }

    static let tapTimeoutMs: Int64 = 350
    static let pinchRatio = 1.0
    static let anchorShare = 0.2
    /// Remote scroll units per point of finger travel (Android: per dp).
    static let scrollUnitsPerPoint = 2.0
    /// Natural scrolling: fingers moving up scroll down (+axis).
    static func axisValue(_ fingerDelta: Double) -> Double { -fingerDelta * scrollUnitsPerPoint }

    private let scrollSlop: Double, zoomSlop: Double, tapSlop: Double, tapTimeout: Int64
    private(set) var kind = Kind.undecided
    private var downAt: Int64 = 0
    private var placed = false, moved = false
    private var ax0 = 0.0, ay0 = 0.0, bx0 = 0.0, by0 = 0.0
    private var span0 = 0.0, cx0 = 0.0, cy0 = 0.0
    private var lastSpan = 0.0, lastX = 0.0, lastY = 0.0
    private var lock = 0
    private var mainPath = 0.0, crossNet = 0.0

    init(scrollSlop: Double, zoomSlop: Double? = nil, tapSlop: Double? = nil, tapTimeout: Int64 = TwoFingerGesture.tapTimeoutMs) {
        self.scrollSlop = scrollSlop
        self.zoomSlop = zoomSlop ?? scrollSlop * 2
        self.tapSlop = tapSlop ?? scrollSlop * 1.5
        self.tapTimeout = tapTimeout
    }

    func reset(_ time: Int64) { kind = .undecided; downAt = time; placed = false; moved = false; lock = 0; mainPath = 0; crossNet = 0 }

    func start(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) {
        ax0 = ax; ay0 = ay; bx0 = bx; by0 = by
        span0 = hypot(bx - ax, by - ay); cx0 = (ax + bx) / 2; cy0 = (ay + by) / 2
        lastSpan = span0; lastX = cx0; lastY = cy0; placed = true
    }

    func move(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) -> Step {
        if !placed { start(ax, ay, bx, by) }
        let span = hypot(bx - ax, by - ay), cx = (ax + bx) / 2, cy = (ay + by) / 2
        if hypot(ax - ax0, ay - ay0) > tapSlop || hypot(bx - bx0, by - by0) > tapSlop { moved = true }
        if kind == .undecided {
            kind = decide(ax - ax0, ay - ay0, bx - bx0, by - by0, bx0 - ax0, by0 - ay0, span - span0, cx - cx0, cy - cy0)
            if kind != .undecided {
                if kind == .scroll { lock = axisLock(cx - cx0, cy - cy0) }
                lastSpan = span; lastX = cx; lastY = cy
            }
            return Step(kind: kind, dx: 0, dy: 0, scale: 1, scrollX: 0, scrollY: 0)
        }
        let dx = cx - lastX, dy = cy - lastY
        let scale = lastSpan > 1 && span > 1 ? span / lastSpan : 1
        lastSpan = span; lastX = cx; lastY = cy
        if kind == .zoom { return Step(kind: kind, dx: dx, dy: dy, scale: scale, scrollX: 0, scrollY: 0) }
        if lock != 0 {
            let main = lock == 1 ? dy : dx, cross = lock == 1 ? dx : dy
            mainPath += abs(main); crossNet += cross
            if abs(crossNet) > scrollSlop * 4 && abs(crossNet) > mainPath * 0.5 { lock = 0 }
        }
        return Step(kind: kind, dx: dx, dy: dy, scale: 1, scrollX: lock == 1 ? 0 : dx, scrollY: lock == 2 ? 0 : dy)
    }

    /// At the last finger's lift: was this a two-finger tap?
    func tap(_ upTime: Int64) -> Bool { placed && kind == .undecided && !moved && upTime - downAt <= tapTimeout }

    private func decide(_ dax: Double, _ day: Double, _ dbx: Double, _ dby: Double, _ sx: Double, _ sy: Double,
                        _ spanChange: Double, _ tx: Double, _ ty: Double) -> Kind {
        let travel = hypot(tx, ty), change = abs(spanChange)
        let pinch = change >= travel * Self.pinchRatio && opposing(dax, day, dbx, dby, sx, sy)
        if pinch && change >= zoomSlop { return .zoom }
        if !pinch && travel >= scrollSlop { return .scroll }
        return .undecided
    }

    private func opposing(_ dax: Double, _ day: Double, _ dbx: Double, _ dby: Double, _ sx: Double, _ sy: Double) -> Bool {
        let length = hypot(sx, sy); if length < 1 { return true }
        let ux = sx / length, uy = sy / length
        let pa = dax * ux + day * uy, pb = dbx * ux + dby * uy
        if pa * pb < 0 { return true }
        return min(abs(pa), abs(pb)) <= max(abs(pa), abs(pb)) * Self.anchorShare
    }

    private func axisLock(_ tx: Double, _ ty: Double) -> Int {
        if abs(ty) >= abs(tx) * 2 { return 1 }
        if abs(tx) >= abs(ty) * 2 { return 2 }
        return 0
    }
}
