package dev.omarchy.gliff

import dev.omarchy.gliff.TwoFingerGesture.Kind
import org.junit.Assert.*
import org.junit.Test

class TouchGesturesTest {
    /** 2.625 px/dp (a 420 dpi phone): touch slop 8 dp = 21 px. */
    private val density = 2.625f
    private val slop = 8*density
    private fun gesture() = TwoFingerGesture(slop).apply { reset(0) }

    /** Two fingers from (a0)/(b0) moving by their own per-sample deltas; returns every step. */
    private fun drive(g: TwoFingerGesture,ax: Float,ay: Float,bx: Float,by: Float,adx: Float,ady: Float,bdx: Float,bdy: Float,samples: Int): List<TwoFingerGesture.Step> {
        g.start(ax,ay,bx,by)
        return (1..samples).map { g.move(ax+adx*it,ay+ady*it,bx+bdx*it,by+bdy*it) }
    }
    private fun sumY(steps: List<TwoFingerGesture.Step>) = steps.sumOf { it.scrollY.toDouble() }
    private fun sumX(steps: List<TwoFingerGesture.Step>) = steps.sumOf { it.scrollX.toDouble() }

    @Test fun parallelVerticalDragScrolls() {
        val g = gesture()
        // Side by side, 50 dp apart, both moving up 4 px per sample.
        val steps = drive(g,400f,800f,530f,800f,0f,-4f,0f,-4f,40)
        assertEquals(Kind.SCROLL,g.kind)
        assertTrue(steps.none { it.kind == Kind.ZOOM })
        // Decided after the slop; everything after it is scroll, vertical only, no zoom factor.
        assertTrue(steps.first { it.kind == Kind.SCROLL }.let { it.scrollX == 0f && it.scrollY == 0f })
        assertEquals(-160.0+slop,sumY(steps),5.0)
        assertEquals(0.0,sumX(steps),0.001)
        assertTrue(steps.all { it.scale == 1f })
    }
    @Test fun parallelHorizontalDragScrolls() {
        val g = gesture()
        val steps = drive(g,400f,800f,400f,930f,5f,0f,5f,0f,30)
        assertEquals(Kind.SCROLL,g.kind)
        assertEquals(150.0-slop,sumX(steps),6.0)
        assertEquals(0.0,sumY(steps),0.001)
    }
    @Test fun pinchOutZooms() {
        val g = gesture()
        // Fingers 100 px apart moving straight apart.
        val steps = drive(g,500f,800f,600f,800f,-4f,0f,4f,0f,30)
        assertEquals(Kind.ZOOM,g.kind)
        assertTrue(steps.none { it.kind == Kind.SCROLL })
        val total = steps.fold(1f) { f,s -> f*s.scale }
        assertTrue("zoom in factor $total",total > 1.5f)
        assertTrue(steps.all { it.scrollX == 0f && it.scrollY == 0f })
    }
    @Test fun pinchInZooms() {
        val g = gesture()
        val steps = drive(g,300f,600f,700f,900f,4f,3f,-4f,-3f,30)
        assertEquals(Kind.ZOOM,g.kind)
        assertTrue(steps.fold(1f) { f,s -> f*s.scale } < 0.8f)
    }
    @Test fun anchoredThumbPinchZooms() {
        // One finger still, the other moving away diagonally: the common one-handed pinch.
        val g = gesture()
        drive(g,500f,900f,600f,800f,0f,0f,4f,-4f,20)
        assertEquals(Kind.ZOOM,g.kind)
    }
    @Test fun realWorldScrollWithFingersDriftingApartStillScrolls() {
        val g = gesture()
        // Moving up together while slowly spreading (about 15% of the travel) and wandering sideways a little.
        val steps = drive(g,400f,800f,520f,800f,-0.3f,-5f,0.4f,-5.2f,50)
        assertEquals(Kind.SCROLL,g.kind)
        assertTrue(steps.none { it.kind == Kind.ZOOM })
        assertTrue(sumY(steps) < -200)
        // And converging a little while scrolling down, fingers stacked diagonally.
        val h = gesture()
        drive(h,400f,700f,480f,820f,0.2f,6f,-0.3f,5.5f,40)
        assertEquals(Kind.SCROLL,h.kind)
    }
    @Test fun sameDirectionUnequalSpeedIsNotAPinch() {
        // Stacked fingers both moving up, one faster: span grows but neither moves against the other.
        val g = gesture()
        drive(g,400f,700f,400f,820f,0f,-6f,0f,-4f,30)
        assertEquals(Kind.SCROLL,g.kind)
    }
    @Test fun twoFingerTapIsRightClick() {
        val g = gesture()
        g.start(400f,800f,520f,800f)
        g.move(402f,801f,519f,798f)
        assertEquals(Kind.UNDECIDED,g.kind)
        assertTrue(g.tap(140))
        // Too slow, or moved, is not a tap.
        assertFalse(g.tap(TwoFingerGesture.TAP_TIMEOUT_MS+1))
        val moved = gesture(); drive(moved,400f,800f,520f,800f,0f,-3f,0f,-3f,15)
        assertFalse(moved.tap(150))
        val pinched = gesture(); drive(pinched,500f,800f,600f,800f,-3f,0f,3f,0f,10)
        assertFalse(pinched.tap(150))
        // A finger alone never reports a two-finger tap.
        assertFalse(TwoFingerGesture(slop).apply { reset(0) }.tap(100))
    }
    @Test fun scrollStaysLockedEvenWhenFingersLaterPinch() {
        val g = gesture()
        drive(g,400f,800f,530f,800f,0f,-5f,0f,-5f,10)
        assertEquals(Kind.SCROLL,g.kind)
        // Continue from the current positions with a clear pinch: still scroll, never a scale.
        var ax = 400f; var bx = 530f
        repeat(30) { ax -= 5; bx += 5; val s = g.move(ax,750f,bx,750f); assertEquals(Kind.SCROLL,s.kind); assertEquals(1f,s.scale) }
        assertEquals(Kind.SCROLL,g.kind)
    }
    @Test fun zoomStaysLockedWhenFingersThenDragTogether() {
        val g = gesture()
        drive(g,500f,800f,600f,800f,-4f,0f,4f,0f,15)
        assertEquals(Kind.ZOOM,g.kind)
        var y = 800f
        repeat(30) { y -= 5; val s = g.move(440f,y,660f,y); assertEquals(Kind.ZOOM,s.kind); assertEquals(0f,s.scrollY); assertEquals(-5f,s.dy,0.001f) }
    }
    @Test fun lockSurvivesLiftingAndReplacingAFinger() {
        val g = gesture()
        drive(g,400f,800f,530f,800f,0f,-5f,0f,-5f,10)
        assertEquals(Kind.SCROLL,g.kind)
        // One finger lifts and comes back somewhere else: re-based, no jump, still scrolling.
        g.start(400f,700f,600f,690f)
        val s = g.move(400f,695f,600f,685f)
        assertEquals(Kind.SCROLL,s.kind)
        assertEquals(-5f,s.scrollY,0.001f)
    }
    @Test fun undecidedWithinSlop() {
        val g = gesture()
        drive(g,400f,800f,530f,800f,0f,-1f,0f,-1f,5)
        assertEquals(Kind.UNDECIDED,g.kind)
    }
    @Test fun verticalLockReleasesForAClearSidewaysMove() {
        val g = gesture()
        drive(g,400f,800f,530f,800f,0f,-5f,0f,-5f,10)
        // Small sideways wander stays vertical-only.
        var x = 0f; var y = 750f
        repeat(10) { x += 1f; y -= 6f; assertEquals(0f,g.move(400f+x,y,530f+x,y).scrollX) }
        // A deliberate sideways drag unlocks horizontal scrolling.
        var unlocked = false
        repeat(30) { x += 6f; if (g.move(400f+x,y,530f+x,y).scrollX != 0f) unlocked = true }
        assertTrue(unlocked)
    }
    @Test fun axisValueIsNaturalAndDensityIndependent() {
        // Fingers up (negative y) scroll down (+axis, Wayland), like content following the fingers.
        assertTrue(TwoFingerGesture.axisValue(-10f,density) > 0)
        assertTrue(TwoFingerGesture.axisValue(10f,density) < 0)
        assertEquals(TwoFingerGesture.axisValue(-10f*density,density),TwoFingerGesture.axisValue(-30f,3f),1e-6)
        assertEquals(-TwoFingerGesture.SCROLL_UNITS_PER_DP*100.0,TwoFingerGesture.axisValue(100*density,density),1e-3)
        assertEquals(0.0,TwoFingerGesture.axisValue(10f,0f),0.0)
    }
}
