package dev.omarchy.gliff

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.view.*
import android.widget.FrameLayout
import kotlin.math.abs

/**
 * Persistent video/cursor parent. Fit/Fill, zoom and pan are local transforms and never change host
 * modes. The video surface and cursor overlay share one picture view, so Android's own transform of
 * touch events into that view keeps taps and the drawn cursor on the same desktop point.
 */
class DesktopViewport(
    context: Context, surface: SurfaceView, private val cursor: RemoteCursorOverlay,
    private val ready: () -> Boolean,
    private val tap: (Float,Float) -> Unit,
    private val cancelInput: () -> Unit,
    private val workspace: (Int) -> Boolean,
    /** Hardware mouse or touchpad-as-mouse events (hover, buttons, wheel), in surface coordinates. */
    private val mouse: (MotionEvent) -> Boolean = { true },
    /** Right click at a surface point: two-finger tap or long press. */
    private val secondary: (Float,Float) -> Unit = { _,_ -> },
    /** Host scroll with the pointer at a surface point: orientation (0 vertical, 1 horizontal), Gliff axis value, stop. */
    private val scroll: (Float,Float,Int,Double,Boolean) -> Unit = { _,_,_,_,_ -> }
) : FrameLayout(context) {
    private val picture = FrameLayout(context)
    private val feedback = Feedback(context)
    private var geometry: SessionState.Geometry? = null
    private var zoom = 1f
    /** Fill: the picture covers the pane and the overflow is cropped; Fit letterboxes. */
    var fill = false
        private set
    /** Picture size and position before zoom, tracked here because layout lags behind requests. */
    private var base = ViewFit.Box(0,0,0,0)
    private var panX = 0f
    private var panY = 0f
    private var multi = false
    private var three = false
    private var threeX = 0f
    private var threeY = 0f
    private var endX = 0f
    private var endY = 0f
    private var animator: ValueAnimator? = null
    private var slide = 0f
    private var slideAnimator: ValueAnimator? = null
    private fun dp(n: Int) = n*resources.displayMetrics.density
    /** Two fingers, decided once per touch: pinch zooms, a drag pans an overflowing picture or else scrolls the host, a tap right-clicks. */
    private val two = TwoFingerGesture(ViewConfiguration.get(context).scaledTouchSlop.toFloat())
    /** Where two fingers came down (surface coordinates): the scroll and right-click point. */
    private var anchorX = 0f
    private var anchorY = 0f
    /** Host scroll axes sent this gesture (bit 0 vertical, bit 1 horizontal), each ended with a stop. */
    private var scrolled = 0
    private val taps = GestureDetector(context,object : GestureDetector.SimpleOnGestureListener() {
        override fun onDown(e: android.view.MotionEvent) = true
        override fun onSingleTapConfirmed(e: android.view.MotionEvent): Boolean {
            if (ready() && !multi) {
                tap(e.x,e.y)
                feedback.pulse(ViewFit.toPane(e.x,width,base.width,zoom,panX+slide),ViewFit.toPane(e.y,height,base.height,zoom,panY))
                performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY)
            }
            return true
        }
        override fun onDoubleTap(e: android.view.MotionEvent): Boolean {
            if (ready()) setZoom(if (zoom > 1.1f) 1f else 2f,e.x,e.y,true)
            return true
        }
        // A one-finger hold is a right click; the surface has no touch drag for it to conflict with.
        override fun onLongPress(e: android.view.MotionEvent) { if (ready() && !multi) rightClick(e.x,e.y,HapticFeedbackConstants.LONG_PRESS) }
    })
    init {
        clipChildren = true; clipToPadding = true; setBackgroundColor(android.graphics.Color.BLACK)
        outlineProvider = object : ViewOutlineProvider() { override fun getOutline(view: View,outline: android.graphics.Outline) { outline.setRoundRect(0,0,view.width,view.height,dp(18)) } }
        clipToOutline = true
        picture.clipChildren = false; picture.clipToPadding = false
        picture.addView(surface,LayoutParams(-1,-1)); picture.addView(cursor,LayoutParams(-1,-1))
        addView(picture,LayoutParams(-1,-1)); addView(feedback,LayoutParams(-1,-1))
        // Finger gestures stay as they are; a mouse never becomes taps, pinches or swipes.
        surface.setOnTouchListener { _,event -> if (isMouse(event)) mouse(event) else handle(event) }
        // Hover and wheel are not touch events; they reach the surface through these listeners.
        surface.setOnHoverListener { _,event -> isMouse(event) && mouse(event) }
        surface.setOnGenericMotionListener { _,event -> isMouse(event) && mouse(event) }
    }
    /** A mouse, or a touchpad driving the mouse pointer, as opposed to fingers on the screen. */
    private fun isMouse(e: MotionEvent) = e.isFromSource(InputDevice.SOURCE_MOUSE)
    /** Over a live desktop the host cursor is the pointer; a second local arrow would trail it. */
    override fun onResolvePointerIcon(event: MotionEvent,pointerIndex: Int): PointerIcon? =
        if (ready() && event.isFromSource(InputDevice.SOURCE_MOUSE)) PointerIcon.getSystemIcon(context,PointerIcon.TYPE_NULL) else super.onResolvePointerIcon(event,pointerIndex)
    fun fit(geometry: SessionState.Geometry) {
        this.geometry = geometry
        if (width <= 0 || height <= 0) return
        val next = ViewFit.base(width,height,geometry.viewWidth,geometry.viewHeight,fill)
        // Keep the desktop point at the pane centre when the pane or stream changes (deck shown or
        // hidden, fold, rotation): pan is stored as a fraction of the zoomed picture.
        if (base.width > 0 && base.height > 0 && next != base) {
            val fx = panX/(base.width*zoom); val fy = panY/(base.height*zoom)
            panX = fx*next.width*zoom; panY = fy*next.height*zoom
        }
        base = next
        cursor.picture(geometry,0,0,next.width,next.height)
        val old = picture.layoutParams as LayoutParams
        if (old.width != next.width || old.height != next.height || old.leftMargin != next.left || old.topMargin != next.top) picture.layoutParams = LayoutParams(next.width,next.height).apply { leftMargin = next.left; topMargin = next.top }
        applyTransform()
    }
    /** Switch Fit/Fill live. Zoom returns to the new base, centred. */
    fun setFill(on: Boolean) {
        if (fill == on) return
        fill = on; animator?.cancel(); zoom = 1f; panX = 0f; panY = 0f
        geometry?.let { fit(it) } ?: applyTransform()
    }
    // Refit after this layout pass: a child layout change requested from inside onSizeChanged is
    // consumed by the same pass and lost, which left the old picture size after a pane change.
    override fun onSizeChanged(w: Int,h: Int,oldw: Int,oldh: Int) { super.onSizeChanged(w,h,oldw,oldh); post { geometry?.let { fit(it) } } }
    fun transform(factor: Float,dx: Float,dy: Float) {
        if (!ready()) return
        setZoom((zoom*factor).coerceIn(1f,3f),base.width/2f,base.height/2f,false)
        panX += dx; panY += dy; applyTransform()
    }
    /** Step the local zoom from a deck button: base (fit or fill), 1.6x, 2.4x, then back. */
    fun toggleZoom() { if (ready()) setZoom(if (zoom < 1.3f) 1.6f else if (zoom < 2f) 2.4f else 1f,base.width/2f,base.height/2f,true) }
    fun reset() { animator?.cancel(); slideAnimator?.cancel(); slide = 0f; zoom = 1f; panX = 0f; panY = 0f; applyTransform() }
    /** Whether part of the picture is outside the pane, so a two-finger drag can bring it in. */
    private fun canPan() = base.width > 0 && ViewFit.overflows(base,zoom,width,height)
    private fun applyTransform() {
        panX = ViewFit.clampPan(panX,base.width,zoom,width); panY = ViewFit.clampPan(panY,base.height,zoom,height)
        // Explicit pivots: the view's own size can still be the previous layout's.
        picture.pivotX = base.width/2f; picture.pivotY = base.height/2f
        picture.scaleX = zoom; picture.scaleY = zoom; picture.translationX = panX+slide; picture.translationY = panY
        feedback.invalidate()
    }
    private fun setZoom(target: Float,focusX: Float,focusY: Float,smooth: Boolean) {
        animator?.cancel()
        val initial = zoom; val startX = panX; val startY = panY
        // Back at the base size a fitted picture recentres; a filled one keeps its pan (clamped).
        val recentre = target == 1f && !fill
        val endPanX = if (recentre) 0f else panX+(focusX-base.width/2f)*(zoom-target)
        val endPanY = if (recentre) 0f else panY+(focusY-base.height/2f)*(zoom-target)
        if (!smooth) { zoom = target; panX = endPanX; panY = endPanY; applyTransform(); return }
        animator = ValueAnimator.ofFloat(0f,1f).apply {
            duration = 220
            addUpdateListener { val f = it.animatedValue as Float; zoom = initial+(target-initial)*f; panX = startX+(endPanX-startX)*f; panY = startY+(endPanY-startY)*f; applyTransform() }
            start()
        }
    }
    private fun centroid(e: android.view.MotionEvent): Pair<Float,Float> {
        var x = 0f; var y = 0f
        for (i in 0 until e.pointerCount) { x += e.getRawX(i); y += e.getRawY(i) }
        return x/e.pointerCount to y/e.pointerCount
    }
    private fun endScroll() { if (scrolled and 1 != 0) scroll(anchorX,anchorY,0,0.0,true); if (scrolled and 2 != 0) scroll(anchorX,anchorY,1,0.0,true); scrolled = 0 }
    private fun rightClick(x: Float,y: Float,haptic: Int) {
        secondary(x,y)
        feedback.pulse(ViewFit.toPane(x,width,base.width,zoom,panX+slide),ViewFit.toPane(y,height,base.height,zoom,panY))
        performHapticFeedback(haptic)
    }
    private fun handle(e: android.view.MotionEvent): Boolean {
        if (!ready()) return true
        if (e.actionMasked == android.view.MotionEvent.ACTION_DOWN) { multi = false; three = false; scrolled = 0; two.reset(e.eventTime) }
        if (e.pointerCount >= 2) { if (!multi) { cancelInput(); val cancel = MotionEvent.obtain(e); cancel.action = MotionEvent.ACTION_CANCEL; taps.onTouchEvent(cancel); cancel.recycle() }; multi = true }
        if (e.pointerCount >= 3 && !three) { three = true; endScroll(); val c = centroid(e); threeX = c.first; threeY = c.second; endX = threeX; endY = threeY }
        if (three) {
            val c = centroid(e)
            if (e.actionMasked == android.view.MotionEvent.ACTION_MOVE) { endX = c.first; endY = c.second }
            if (e.actionMasked == android.view.MotionEvent.ACTION_POINTER_UP && e.pointerCount == 3) {
                if (abs(endX-threeX) > dp(70) && abs(endX-threeX) > abs(endY-threeY)*1.5f) {
                    val direction = if (endX < threeX) 1 else -1
                    if(workspace(direction)) {
                        slideAnimator?.cancel()
                        slideAnimator = ValueAnimator.ofFloat(0f,direction*dp(24),0f).apply { duration = 230; addUpdateListener { slide = it.animatedValue as Float; applyTransform() }; start() }
                    }
                }
            }
            return true
        }
        if (multi) {
            // Raw (screen) positions: the picture zooms under the fingers, so local ones would feed back.
            when (e.actionMasked) {
                MotionEvent.ACTION_POINTER_DOWN -> { endScroll(); if (e.pointerCount == 2) { two.start(e.getRawX(0),e.getRawY(0),e.getRawX(1),e.getRawY(1)); anchorX = (e.getX(0)+e.getX(1))/2; anchorY = (e.getY(0)+e.getY(1))/2 } }
                MotionEvent.ACTION_MOVE -> if (e.pointerCount == 2) {
                    val step = two.move(e.getRawX(0),e.getRawY(0),e.getRawX(1),e.getRawY(1))
                    when (step.kind) {
                        TwoFingerGesture.Kind.ZOOM -> {
                            if (step.scale != 1f) setZoom((zoom*step.scale).coerceIn(1f,3f),(e.getX(0)+e.getX(1))/2,(e.getY(0)+e.getY(1))/2,false)
                            if (canPan() && (step.dx != 0f || step.dy != 0f)) { panX += step.dx; panY += step.dy; applyTransform() }
                        }
                        // Two fingers pan whenever the picture overflows (zoomed in, or filled); otherwise they scroll the host.
                        TwoFingerGesture.Kind.SCROLL -> if (canPan()) { panX += step.dx; panY += step.dy; applyTransform() } else {
                            val density = resources.displayMetrics.density
                            if (step.scrollY != 0f) { scroll(anchorX,anchorY,0,TwoFingerGesture.axisValue(step.scrollY,density),false); scrolled = scrolled or 1 }
                            if (step.scrollX != 0f) { scroll(anchorX,anchorY,1,TwoFingerGesture.axisValue(step.scrollX,density),false); scrolled = scrolled or 2 }
                        }
                        TwoFingerGesture.Kind.UNDECIDED -> {}
                    }
                }
                MotionEvent.ACTION_POINTER_UP -> {
                    endScroll()
                    val i = (0 until e.pointerCount).filter { it != e.actionIndex }
                    if (i.size == 2) two.start(e.getRawX(i[0]),e.getRawY(i[0]),e.getRawX(i[1]),e.getRawY(i[1]))
                }
                MotionEvent.ACTION_UP -> { endScroll(); if (two.tap(e.eventTime)) rightClick(anchorX,anchorY,HapticFeedbackConstants.VIRTUAL_KEY) }
                MotionEvent.ACTION_CANCEL -> endScroll()
            }
            return true
        }
        taps.onTouchEvent(e)
        if (e.actionMasked == android.view.MotionEvent.ACTION_CANCEL) cancelInput()
        return true
    }
    private inner class Feedback(context: Context) : View(context) {
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = android.graphics.Color.WHITE; style = Paint.Style.STROKE; strokeWidth = dp(1).coerceAtLeast(1f) }
        private var cx = 0f; private var cy = 0f; private var progress = 1f
        init { isClickable = false; importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO }
        fun pulse(x: Float,y: Float) { cx = x; cy = y; ValueAnimator.ofFloat(0f,1f).apply { duration = 280; addUpdateListener { progress = it.animatedValue as Float; invalidate() }; start() } }
        private val map = Paint(Paint.ANTI_ALIAS_FLAG)
        /** While part of the desktop is out of view (zoomed or filled), a corner map shows which part is in view. */
        private fun minimap(canvas: Canvas) {
            if (!canPan() || base.width <= 0 || base.height <= 0) return
            val w = dp(96); val h = w*base.height/base.width; val left = dp(12); val top = height-h-dp(12); val r = dp(6)
            map.style = Paint.Style.FILL; map.color = 0xb3101012.toInt(); canvas.drawRoundRect(left,top,left+w,top+h,r,r,map)
            map.style = Paint.Style.STROKE; map.strokeWidth = dp(1); map.color = 0x66ffffff; canvas.drawRoundRect(left,top,left+w,top+h,r,r,map)
            // Visible window in picture coordinates, clamped to the picture itself.
            val bw = base.width.toFloat(); val bh = base.height.toFloat()
            val x0 = ViewFit.toLocal(0f,this@DesktopViewport.width,base.width,zoom,panX).coerceIn(0f,bw); val x1 = ViewFit.toLocal(this@DesktopViewport.width.toFloat(),this@DesktopViewport.width,base.width,zoom,panX).coerceIn(0f,bw)
            val y0 = ViewFit.toLocal(0f,this@DesktopViewport.height,base.height,zoom,panY).coerceIn(0f,bh); val y1 = ViewFit.toLocal(this@DesktopViewport.height.toFloat(),this@DesktopViewport.height,base.height,zoom,panY).coerceIn(0f,bh)
            val sx = w/bw; val sy = h/bh
            map.style = Paint.Style.FILL; map.color = 0x552fc6c8; canvas.drawRoundRect(left+x0*sx,top+y0*sy,left+x1*sx,top+y1*sy,r/2,r/2,map)
            map.style = Paint.Style.STROKE; map.strokeWidth = dp(1.5f.toInt().coerceAtLeast(1))*1.5f; map.color = 0xff2fc6c8.toInt(); canvas.drawRoundRect(left+x0*sx,top+y0*sy,left+x1*sx,top+y1*sy,r/2,r/2,map)
        }
        override fun onDraw(canvas: Canvas) { minimap(canvas); if (progress < 1f) { paint.alpha = ((1f-progress)*220).toInt(); canvas.drawCircle(cx,cy,dp(9)+dp(18)*progress,paint) } }
    }
}
