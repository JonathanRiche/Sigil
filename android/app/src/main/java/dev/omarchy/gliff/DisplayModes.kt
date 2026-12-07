package dev.omarchy.gliff

import kotlin.math.roundToInt

/** How the desktop is shown: one user-facing choice, persisted under [PREFERENCE]. */
enum class DisplayMode(val key: String,val title: String,val detail: String) {
    FIT("fit","Mirror, fit","Whole desktop, letterboxed to fit this screen"),
    FILL("fill","Mirror, fill","Covers this screen and crops the edges; two fingers pan"),
    PHONE("phone","Phone-sized screen","A private desktop shaped like this screen; starts empty");
    /** Fit and Fill mirror the same host output; only the local transform differs. */
    val mirror get() = this != PHONE
    companion object {
        const val PREFERENCE = "display_mode"
        /** Older builds stored only the private-screen flag; it seeds the choice once. */
        fun parse(value: String?,legacyPrivate: Boolean = false) = entries.firstOrNull { it.key == value } ?: if (legacyPrivate) PHONE else FIT
    }
}

/** Ceiling for the requested video size. Separate from [DisplayMode]. */
enum class StreamQuality(val key: String,val title: String,val detail: String) {
    AUTO("auto","Auto","Sharpest picture this phone decodes at 60 fps"),
    HD("1080p","1080p","Lighter: for a weak link or a hot phone"),
    MAX("max","Maximum","Largest size the decoder accepts; frame rate may drop");
    companion object {
        const val PREFERENCE = "stream_quality"
        fun parse(value: String?) = entries.firstOrNull { it.key == value } ?: AUTO
    }
}

/** What the platform decoder declares. Android's MediaCodecInfo sits behind this so selection is testable. */
interface DecoderLimits {
    val name: String
    fun sizeSupported(width: Int,height: Int): Boolean
    /** Whether [fps] is declared for this size: performance points when the codec lists them, else its declared rate limits. */
    fun rateSupported(width: Int,height: Int,fps: Int): Boolean
    /** How [rateSupported] decides, for diagnostics. */
    val rateSource: String
}

/** A landscape box the stream must fit in. The box is also the Hello capability sent to the server. */
data class StreamCeiling(val width: Int,val height: Int,val reason: String) {
    val pixels get() = width.toLong()*height
    fun contains(other: StreamCeiling) = other.width <= width && other.height <= height
    override fun toString() = "${width}x$height ($reason)"
}

object StreamCeilings {
    const val FPS = 60
    /** The core, the server and [AvcSps] all bound one frame by these. */
    const val MAX_SIDE = 4096
    const val MAX_PIXELS = 3840L*2160
    /** Largest first. Wide boxes keep ultrawide desktops at full width when 4K is out of reach. */
    val BOXES = listOf(3840 to 2160,3440 to 1440,2560 to 1600,2560 to 1440,1920 to 1200,1920 to 1080,1280 to 720,640 to 480)
    /** The pre-ceiling behaviour: the first of these the decoder accepts. */
    private val LEGACY = listOf(1920 to 1080,1280 to 720,640 to 480)
    /** No capability information at all: the old 1080p box. */
    val FALLBACK = StreamCeiling(1920,1080,"fallback, no decoder capabilities")

    fun select(limits: DecoderLimits?,quality: StreamQuality): StreamCeiling {
        if (limits == null) return FALLBACK
        fun sized(w: Int,h: Int) = w <= MAX_SIDE && h <= MAX_SIDE && w.toLong()*h <= MAX_PIXELS && runCatching { limits.sizeSupported(w,h) }.getOrDefault(false)
        if (quality == StreamQuality.HD) {
            for ((w,h) in LEGACY) if (sized(w,h)) return StreamCeiling(w,h,"1080p setting, ${limits.name}")
            return FALLBACK
        }
        for ((w,h) in BOXES) {
            if (!sized(w,h)) continue
            if (quality == StreamQuality.MAX) return StreamCeiling(w,h,"largest size, ${limits.name}")
            if (runCatching { limits.rateSupported(w,h,FPS) }.getOrDefault(false)) return StreamCeiling(w,h,"$FPS fps by ${limits.rateSource}, ${limits.name}")
        }
        // Nothing declared at 60 fps: keep the old behaviour rather than guess higher.
        for ((w,h) in LEGACY) if (sized(w,h)) return StreamCeiling(w,h,"no $FPS fps declaration, ${limits.name}")
        return FALLBACK
    }
    /**
     * Phone-sized screen: the private output takes the pane's shape, which can be taller than a
     * landscape box (2504x2166 unfolded with the deck hidden). A square of the window's longest side
     * covers every pane and rotation when the decoder accepts it within the same pixel budget; else
     * the landscape box, which the server fits the pane into.
     */
    fun forPhone(limits: DecoderLimits?,quality: StreamQuality,longestSide: Int): StreamCeiling {
        val box = select(limits,quality)
        if (limits == null || quality == StreamQuality.HD) return box
        val side = minOf(longestSide,MAX_SIDE) and 1.inv()
        if (side < 2 || side.toLong()*side > box.pixels || box.contains(StreamCeiling(side,side,""))) return box
        val supported = runCatching { limits.sizeSupported(side,side) && (quality == StreamQuality.MAX || limits.rateSupported(side,side,FPS)) }.getOrDefault(false)
        return if (supported) StreamCeiling(side,side,"phone screen, ${box.reason}") else box
    }
}

/** One Resize request: physical size and scale in thousandths. */
data class StreamRequest(val width: Int,val height: Int,val scaleMilli: Int) {
    companion object {
        /**
         * Mirroring: the server fits the host output into the requested size and never scales up
         * (Gliff fit_mirror), so asking for the whole ceiling streams the output at its native size
         * whenever it fits, whatever the pane. The 1080p setting keeps the old pane-shaped request.
         * Phone-sized screen: the request sets the private output's size, so it is the pane itself.
         */
        fun of(mode: DisplayMode,quality: StreamQuality,paneWidth: Int,paneHeight: Int,ceiling: StreamCeiling,density: Float): StreamRequest? {
            if (paneWidth <= 0 || paneHeight <= 0) return null
            if (mode.mirror && quality != StreamQuality.HD) return StreamRequest(ceiling.width,ceiling.height,1000)
            val fitted = Viewport.fit(paneWidth,paneHeight,ceiling.width,ceiling.height,ceiling.pixels)
            return StreamRequest(fitted.first,fitted.second,if (mode.mirror) 1000 else PhoneScreen.scaleMilli(density))
        }
    }
}

/** Local picture placement inside the video pane: fit (letterbox) or fill (cover and crop), then zoom and pan. */
object ViewFit {
    data class Box(val left: Int,val top: Int,val width: Int,val height: Int)
    fun base(paneWidth: Int,paneHeight: Int,viewWidth: Int,viewHeight: Int,fill: Boolean): Box {
        require(paneWidth > 0 && paneHeight > 0 && viewWidth > 0 && viewHeight > 0)
        val sx = paneWidth.toDouble()/viewWidth; val sy = paneHeight.toDouble()/viewHeight
        val (w,h) = if (fill) {
            // Cover: the limiting side matches the pane exactly, never a pixel short.
            val s = maxOf(sx,sy)
            maxOf(paneWidth,(viewWidth*s).roundToInt()) to maxOf(paneHeight,(viewHeight*s).roundToInt())
        } else {
            val s = minOf(sx,sy)
            maxOf(1,(viewWidth*s).toInt()) to maxOf(1,(viewHeight*s).toInt())
        }
        return Box((paneWidth-w)/2,(paneHeight-h)/2,w,h)
    }
    /** Largest pan either way along one axis: half of what overflows the pane. */
    fun maxPan(baseSize: Int,zoom: Float,paneSize: Int) = maxOf(0f,(baseSize*zoom-paneSize)/2f)
    fun clampPan(pan: Float,baseSize: Int,zoom: Float,paneSize: Int): Float { val limit = maxPan(baseSize,zoom,paneSize); return pan.coerceIn(-limit,limit) }
    fun overflows(base: Box,zoom: Float,paneWidth: Int,paneHeight: Int) = base.width*zoom > paneWidth+0.5f || base.height*zoom > paneHeight+0.5f
    /** Pane coordinate to picture-local coordinate: the inverse of the centred scale and pan Android applies. */
    fun toLocal(pane: Float,paneSize: Int,baseSize: Int,zoom: Float,pan: Float) = (pane-paneSize/2f-pan)/zoom+baseSize/2f
    fun toPane(local: Float,paneSize: Int,baseSize: Int,zoom: Float,pan: Float) = paneSize/2f+pan+(local-baseSize/2f)*zoom
}

/** The private headless output Gliff creates for a phone-sized session, and the host actions that use it. */
object PhoneScreen {
    /** Gliff names its headless output after the server process: `gliff-<pid>`. */
    val OUTPUT = Regex("gliff-[0-9]{1,10}")
    const val MOVE_WORKSPACE = 19
    const val MOVE_WINDOW = 20
    const val RETURN_ALL = 21
    /**
     * Desktop scale for the private output. Android density 3.0 (480 dpi) gives 2.0, so desktop UI
     * reads at a phone viewing distance. XWayland games under Omarchy's force_zero_scaling still
     * render at full pixel size.
     */
    fun scaleMilli(density: Float): Int {
        if (!density.isFinite() || density <= 0f) return 1000
        val quarter = (density/1.5f*4f).roundToInt().coerceIn(4,12)
        return quarter*250
    }
    /**
     * This session's output among the host's outputs. One `gliff-<pid>` output is ours; with several
     * (another Gliff client), the one matching this stream's size, and none when that is ambiguous.
     */
    fun sessionOutput(outputs: List<RemoteOutput>,streamWidth: Int,streamHeight: Int): String? {
        val headless = outputs.filter { OUTPUT.matches(it.name) }
        headless.singleOrNull()?.let { return it.name }
        return headless.filter { it.width == streamWidth && it.height == streamHeight }.singleOrNull()?.name
    }
    fun workspaceIdentity(id: Int,output: String): String? = if (id in 1..999_999_999 && OUTPUT.matches(output)) "$id/$output" else null
    fun windowIdentity(address: String,output: String): String? =
        if (address.matches(Regex("0x[0-9a-fA-F]{1,16}")) && OUTPUT.matches(output)) "$address/$output" else null
    /** Regular workspaces currently on [output]; returning them first keeps their numbers on the real monitor. */
    fun workspacesOn(state: RemoteDesktopState?,output: String) = state?.workspaces.orEmpty().filter { it.id > 0 && it.monitor == output }
    /** Disconnect plan for a phone-sized session: move its workspaces back first when there is something to move. */
    fun shouldReturnFirst(private: Boolean,output: String?,state: RemoteDesktopState?) =
        private && output != null && workspacesOn(state,output).isNotEmpty()
}

/** Runs one completion exactly once, whichever of the action result or the timeout comes first. */
class OneShot(private var action: (() -> Unit)?) {
    fun fire(): Boolean { val run = action ?: return false; action = null; run(); return true }
    val pending get() = action != null
}
