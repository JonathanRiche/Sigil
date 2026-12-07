package dev.omarchy.gliff

import kotlin.math.abs
import kotlin.math.hypot

/**
 * One two-finger touch sequence, decided once like a laptop trackpad (macOS, Windows Precision):
 * both fingers travelling together scroll; the distance between them clearly changing, with the
 * fingers moving apart or together, zooms; both resting briefly and lifting is a tap (right click).
 * The decision is locked until every finger lifts, so a scroll never turns into a zoom halfway.
 * Pure geometry: positions are pixels in one fixed space (not one that zooms under the fingers),
 * times are milliseconds.
 */
class TwoFingerGesture(
    /** Shared (centroid) travel that decides a scroll; the system touch slop. */
    private val scrollSlop: Float,
    /** Change of finger distance that decides a pinch. */
    private val zoomSlop: Float = scrollSlop*2,
    /** Largest travel of either finger that still counts as a tap. */
    private val tapSlop: Float = scrollSlop*1.5f,
    /** First finger down to last finger up, for a tap. */
    private val tapTimeout: Long = TAP_TIMEOUT_MS
) {
    enum class Kind { UNDECIDED, SCROLL, ZOOM }
    /** Movement since the previous sample, in the decided kind's terms. Scroll deltas are axis-locked. */
    class Step(val kind: Kind, val dx: Float, val dy: Float, val scale: Float, val scrollX: Float, val scrollY: Float)
    var kind = Kind.UNDECIDED; private set
    private var downAt = 0L
    private var placed = false
    private var moved = false
    private var ax0 = 0f; private var ay0 = 0f; private var bx0 = 0f; private var by0 = 0f
    private var span0 = 0f; private var cx0 = 0f; private var cy0 = 0f
    private var lastSpan = 0f; private var lastX = 0f; private var lastY = 0f
    /** Scroll axis lock: 0 both, 1 vertical only, 2 horizontal only. Released by a clear sideways move. */
    private var lock = 0
    private var mainPath = 0f; private var crossNet = 0f

    /** First finger down: a new sequence. */
    fun reset(time: Long) { kind = Kind.UNDECIDED; downAt = time; placed = false; moved = false; lock = 0; mainPath = 0f; crossNet = 0f }
    /** Two fingers are (again) on the surface. A decided kind is kept; only the baseline moves. */
    fun start(ax: Float, ay: Float, bx: Float, by: Float) {
        ax0 = ax; ay0 = ay; bx0 = bx; by0 = by
        span0 = hypot(bx-ax,by-ay); cx0 = (ax+bx)/2; cy0 = (ay+by)/2
        lastSpan = span0; lastX = cx0; lastY = cy0; placed = true
    }
    fun move(ax: Float, ay: Float, bx: Float, by: Float): Step {
        if (!placed) start(ax,ay,bx,by)
        val span = hypot(bx-ax,by-ay); val cx = (ax+bx)/2; val cy = (ay+by)/2
        if (hypot(ax-ax0,ay-ay0) > tapSlop || hypot(bx-bx0,by-by0) > tapSlop) moved = true
        if (kind == Kind.UNDECIDED) {
            kind = decide(ax-ax0,ay-ay0,bx-bx0,by-by0,bx0-ax0,by0-ay0,span-span0,cx-cx0,cy-cy0)
            // Deltas start at the decision, so nothing jumps by the slop that was needed to decide.
            if (kind != Kind.UNDECIDED) {
                if (kind == Kind.SCROLL) lock = axisLock(cx-cx0,cy-cy0)
                lastSpan = span; lastX = cx; lastY = cy
            }
            return Step(kind,0f,0f,1f,0f,0f)
        }
        val dx = cx-lastX; val dy = cy-lastY
        val scale = if (lastSpan > 1f && span > 1f) span/lastSpan else 1f
        lastSpan = span; lastX = cx; lastY = cy
        if (kind == Kind.ZOOM) return Step(kind,dx,dy,scale,0f,0f)
        if (lock != 0) {
            val main = if (lock == 1) dy else dx; val cross = if (lock == 1) dx else dy
            mainPath += abs(main); crossNet += cross
            if (abs(crossNet) > scrollSlop*4 && abs(crossNet) > mainPath*0.5f) lock = 0
        }
        return Step(kind,dx,dy,1f,if (lock == 1) 0f else dx,if (lock == 2) 0f else dy)
    }
    /** At the last finger's lift: was this a two-finger tap? */
    fun tap(upTime: Long) = placed && kind == Kind.UNDECIDED && !moved && upTime-downAt <= tapTimeout

    private fun decide(dax: Float, day: Float, dbx: Float, dby: Float, sx: Float, sy: Float, spanChange: Float, tx: Float, ty: Float): Kind {
        val travel = hypot(tx,ty); val change = abs(spanChange)
        val pinch = change >= travel*PINCH_RATIO && opposing(dax,day,dbx,dby,sx,sy)
        return when {
            pinch && change >= zoomSlop -> Kind.ZOOM
            !pinch && travel >= scrollSlop -> Kind.SCROLL
            else -> Kind.UNDECIDED
        }
    }
    /** Along the line between the fingers they move apart or together, or one stays put (thumb anchored). */
    private fun opposing(dax: Float, day: Float, dbx: Float, dby: Float, sx: Float, sy: Float): Boolean {
        val length = hypot(sx,sy); if (length < 1f) return true
        val ux = sx/length; val uy = sy/length
        val pa = dax*ux+day*uy; val pb = dbx*ux+dby*uy
        if (pa*pb < 0) return true
        val small = minOf(abs(pa),abs(pb)); val large = maxOf(abs(pa),abs(pb))
        return small <= large*ANCHOR_SHARE
    }
    /** A clearly vertical or horizontal start scrolls only that axis, like a laptop touchpad. */
    private fun axisLock(tx: Float, ty: Float) = when { abs(ty) >= abs(tx)*2 -> 1; abs(tx) >= abs(ty)*2 -> 2; else -> 0 }

    companion object {
        const val TAP_TIMEOUT_MS = 350L
        /** Span change must at least equal shared travel to be a pinch: an anchored-thumb pinch is 2x, a drifting scroll well under 1x. */
        const val PINCH_RATIO = 1f
        /** Same-direction motion where one finger does at most this share of the other's still reads as one finger anchored. */
        const val ANCHOR_SHARE = 0.2f
        /** Remote scroll units (Wayland finger-scroll "pixels") per dp of finger travel. */
        const val SCROLL_UNITS_PER_DP = 2f
        /**
         * Finger movement (pixels, +down/+right) to a Gliff axis value. Natural scrolling, as on a
         * phone or a Mac: content follows the fingers, so fingers moving up scroll down (+axis).
         */
        fun axisValue(fingerDelta: Float, density: Float) = if (density > 0f) -fingerDelta/density*SCROLL_UNITS_PER_DP.toDouble() else 0.0
    }
}
