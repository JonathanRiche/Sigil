package dev.omarchy.gliff

import org.junit.Assert.*
import org.junit.Test
import kotlin.math.abs
import kotlin.math.roundToInt

class DisplayModesTest {
    /** A decoder described by its size range and a macroblocks-per-second budget, like MediaCodec's declared limits. */
    private class Fake(val maxW: Int,val maxH: Int,val blocksPerSecond: Long?,override val rateSource: String = "declared rates") : DecoderLimits {
        override val name = "fake.avc.decoder"
        override fun sizeSupported(width: Int,height: Int) = width in 2..maxW && height in 2..maxH
        override fun rateSupported(width: Int,height: Int,fps: Int): Boolean {
            val budget = blocksPerSecond ?: return false
            return sizeSupported(width,height) && ((width+15)/16).toLong()*((height+15)/16)*fps <= budget
        }
    }
    /** Gliff fit_mirror (crates/gliff-server/src/session.rs): fit the output into the window, never up, even sides. */
    private fun serverMirror(outW: Int,outH: Int,winW: Int,winH: Int,encoderMax: Int = 4096): Pair<Int,Int> {
        val fit = minOf(winW.toDouble()/outW,winH.toDouble()/outH,1.0)
        var w = maxOf(2,(outW*fit).roundToInt()) and 1.inv(); var h = maxOf(2,(outH*fit).roundToInt()) and 1.inv()
        if (w > encoderMax || h > encoderMax) { val s = minOf(encoderMax.toDouble()/w,encoderMax.toDouble()/h); w = (w*s).toInt() and 1.inv(); h = (h*s).toInt() and 1.inv() }
        return w to h
    }
    private fun validForCore(w: Int,h: Int) = w in 2..4096 && h in 2..4096 && w % 2 == 0 && h % 2 == 0 && w.toLong()*h <= 3840L*2160

    @Test fun ceilingFollowsDeclaredSixtyFpsRates() {
        // A 4K60-class decoder (typical current Snapdragon declaration).
        val fourK = Fake(4096,4096,(4096/16)*(2304/16)*60L)
        assertEquals(3840 to 2160,StreamCeilings.select(fourK,StreamQuality.AUTO).let { it.width to it.height })
        // Only level-5.1 throughput (983040 MB/s): 4K and 3440x1440 miss 60 fps, 2560x1600 makes it.
        val level51 = Fake(4096,2304,983_040L)
        assertEquals(2560 to 1600,StreamCeilings.select(level51,StreamQuality.AUTO).let { it.width to it.height })
        // Maximum ignores the frame-rate declaration but keeps the size and core limits.
        assertEquals(3840 to 2160,StreamCeilings.select(level51,StreamQuality.MAX).let { it.width to it.height })
        // 1080p is the previous behaviour.
        assertEquals(1920 to 1080,StreamCeilings.select(fourK,StreamQuality.HD).let { it.width to it.height })
        // A 1080p-only decoder stays at 1080p in every setting.
        val small = Fake(1920,1088,(120L*68)*60)
        for (quality in StreamQuality.entries) assertEquals(1920 to 1080,StreamCeilings.select(small,quality).let { it.width to it.height })
    }
    @Test fun ceilingFallsBackConservatively() {
        assertEquals(StreamCeilings.FALLBACK,StreamCeilings.select(null,StreamQuality.AUTO))
        // No frame-rate declaration at all: no guessing above the old box.
        assertEquals(1920 to 1080,StreamCeilings.select(Fake(4096,4096,null),StreamQuality.AUTO).let { it.width to it.height })
        val broken = object : DecoderLimits {
            override val name = "broken"; override val rateSource = "none"
            override fun sizeSupported(width: Int,height: Int): Boolean = throw IllegalArgumentException()
            override fun rateSupported(width: Int,height: Int,fps: Int): Boolean = throw IllegalArgumentException()
        }
        assertEquals(StreamCeilings.FALLBACK,StreamCeilings.select(broken,StreamQuality.AUTO))
        // Decoder boxes never exceed what the core and the SPS check accept.
        for (quality in StreamQuality.entries) {
            val c = StreamCeilings.select(Fake(8192,8192,Long.MAX_VALUE),quality)
            assertTrue("$c",validForCore(c.width,c.height))
        }
    }
    @Test fun ownerUltrawideBeforeAndAfter() {
        val density = 3f // 480 dpi
        val ceiling = StreamCeilings.select(Fake(4096,4096,(4096/16)*(2304/16)*60L),StreamQuality.AUTO)
        for ((paneW,paneH) in listOf(2504 to 1038,2504 to 2166)) {
            // Old: a pane-shaped request inside a 1920x1080 box.
            val old = StreamRequest.of(DisplayMode.FIT,StreamQuality.HD,paneW,paneH,StreamCeiling(1920,1080,"old"),density)!!
            val oldStream = serverMirror(2560,1080,old.width,old.height)
            // New: the whole ceiling, so the server sends the output at its native size.
            val now = StreamRequest.of(DisplayMode.FILL,StreamQuality.AUTO,paneW,paneH,ceiling,density)!!
            assertEquals(StreamRequest(3840,2160,1000),now)
            assertTrue(validForCore(now.width,now.height))
            assertEquals(2560 to 1080,serverMirror(2560,1080,now.width,now.height))
            if (paneH == 1038) {
                assertEquals(StreamRequest(1920,794,1000),old)
                assertEquals(1882 to 794,oldStream) // what the phone negotiated in the field
            } else {
                assertEquals(1248 to 1080,old.width to old.height)
                assertEquals(1248 to 526,oldStream)
            }
        }
        // A decoder only good for 2560x1600 at 60 fps still gets the ultrawide at full size.
        val level51 = StreamCeilings.select(Fake(4096,2304,983_040L),StreamQuality.AUTO)
        assertEquals(2560 to 1080,serverMirror(2560,1080,level51.width,level51.height))
        // A 3440x1440 ultrawide on that decoder is scaled into the box, still within it.
        val wide = serverMirror(3440,1440,level51.width,level51.height)
        assertEquals(2560 to 1072,wide)
    }
    @Test fun phoneSizedScreenRequestsThePaneAtPhoneScale() {
        val ceiling = StreamCeiling(3840,2160,"test")
        assertEquals(StreamRequest(2504,1038,2000),StreamRequest.of(DisplayMode.PHONE,StreamQuality.AUTO,2504,1038,ceiling,3f))
        // A landscape box clips the unfolded pane's height; the phone box covers it.
        assertEquals(StreamRequest(2496,2160,2000),StreamRequest.of(DisplayMode.PHONE,StreamQuality.MAX,2504,2166,ceiling,3f))
        val fourK = Fake(4096,4096,(4096/16)*(2304/16)*60L)
        val phone = StreamCeilings.forPhone(fourK,StreamQuality.AUTO,2504)
        assertEquals(2504 to 2504,phone.width to phone.height); assertTrue(validForCore(phone.width,phone.height))
        for ((w,h) in listOf(2504 to 1038,2504 to 2166,2166 to 2504,1038 to 2504)) assertEquals(StreamRequest(w,h,2000),StreamRequest.of(DisplayMode.PHONE,StreamQuality.AUTO,w,h,phone,3f))
        // Decoders that cannot take the square keep the landscape box.
        assertEquals(3840 to 2160,StreamCeilings.forPhone(Fake(4096,2304,Long.MAX_VALUE),StreamQuality.AUTO,2504).let { it.width to it.height })
        assertEquals(1920 to 1080,StreamCeilings.forPhone(fourK,StreamQuality.HD,2504).let { it.width to it.height })
        assertEquals(StreamCeilings.FALLBACK,StreamCeilings.forPhone(null,StreamQuality.AUTO,2504))
        // 1080p setting caps the private screen too.
        val hd = StreamRequest.of(DisplayMode.PHONE,StreamQuality.HD,2504,1038,StreamCeiling(1920,1080,"hd"),3f)!!
        assertEquals(1920 to 794,hd.width to hd.height)
        assertNull(StreamRequest.of(DisplayMode.FIT,StreamQuality.AUTO,0,1038,ceiling,3f))
        assertEquals(2000,PhoneScreen.scaleMilli(3f)); assertEquals(1750,PhoneScreen.scaleMilli(2.625f))
        assertEquals(1000,PhoneScreen.scaleMilli(1f)); assertEquals(1000,PhoneScreen.scaleMilli(Float.NaN)); assertEquals(3000,PhoneScreen.scaleMilli(9f))
        for (scale in listOf(PhoneScreen.scaleMilli(3f),PhoneScreen.scaleMilli(0.5f),PhoneScreen.scaleMilli(9f))) assertTrue(scale in 500..4000)
    }
    @Test fun fitAndFillPlaceTheUltrawide() {
        assertEquals(ViewFit.Box(22,0,2460,1038),ViewFit.base(2504,1038,2560,1080,false))
        assertEquals(ViewFit.Box(0,-9,2504,1056),ViewFit.base(2504,1038,2560,1080,true))
        assertEquals(ViewFit.Box(0,555,2504,1056),ViewFit.base(2504,2166,2560,1080,false))
        val tall = ViewFit.base(2504,2166,2560,1080,true)
        assertEquals(2166,tall.height); assertEquals(5134,tall.width); assertEquals(-1315,tall.left)
        // Fill can pan at the base zoom; fit cannot.
        assertEquals(1315f,ViewFit.maxPan(tall.width,1f,2504),0.01f)
        assertEquals(0f,ViewFit.maxPan(2460,1f,2504),0.01f)
        assertTrue(ViewFit.overflows(tall,1f,2504,2166))
        assertFalse(ViewFit.overflows(ViewFit.base(2504,1038,2560,1080,false),1f,2504,1038))
        assertEquals(-1315f,ViewFit.clampPan(-5000f,tall.width,1f,2504),0.01f)
    }
    @Test fun fillMappingRoundTripsBetweenTouchDesktopAndCursor() {
        // 2560x1080 stream of a 1.25-scaled output: 2048x864 logical.
        val geometry = SessionState.Geometry(1,2560,1080,1250)
        val logicalW = geometry.width*1000.0/geometry.scale; val logicalH = geometry.height*1000.0/geometry.scale
        for ((paneW,paneH) in listOf(2504 to 1038,2504 to 2166,1038 to 2504)) for (fill in listOf(false,true)) for (zoom in listOf(1f,1.6f,2.4f)) {
            val base = ViewFit.base(paneW,paneH,geometry.viewWidth,geometry.viewHeight,fill)
            for ((wantX,wantY) in listOf(0.37f to 0.61f,0.99f to 0.01f)) {
                val panX = ViewFit.clampPan((wantX-0.5f)*900f,base.width,zoom,paneW); val panY = ViewFit.clampPan((wantY-0.5f)*700f,base.height,zoom,paneH)
                val touchX = paneW*wantX; val touchY = paneH*wantY
                // Android hands the surface its own unscaled coordinates; ViewFit.toLocal is that inverse.
                val localX = ViewFit.toLocal(touchX,paneW,base.width,zoom,panX); val localY = ViewFit.toLocal(touchY,paneH,base.height,zoom,panY)
                val remote = PointerMapping.remote(localX.toDouble(),localY.toDouble(),base.width,base.height,geometry)
                val inside = localX in 0f..base.width.toFloat() && localY in 0f..base.height.toFloat()
                if (!inside) { assertNull(remote); continue }
                checkNotNull(remote)
                // The cursor overlay draws a logical position at picture + logical*picture/logical size.
                val drawnX = remote.first*base.width/logicalW; val drawnY = remote.second*base.height/logicalH
                val paneX = ViewFit.toPane(drawnX.toFloat(),paneW,base.width,zoom,panX); val paneY = ViewFit.toPane(drawnY.toFloat(),paneH,base.height,zoom,panY)
                assertTrue("x $paneW x $paneH fill=$fill zoom=$zoom: $paneX vs $touchX",abs(paneX-touchX) < 1.5f)
                assertTrue("y $paneW x $paneH fill=$fill zoom=$zoom: $paneY vs $touchY",abs(paneY-touchY) < 1.5f)
            }
        }
        // Filled, every pane pixel is desktop: the pane corners map inside the remote desktop.
        val base = ViewFit.base(2504,2166,2560,1080,true)
        for ((x,y) in listOf(0.5f to 0.5f,2503.5f to 2165.5f)) {
            val local = ViewFit.toLocal(x,2504,base.width,1f,0f) to ViewFit.toLocal(y,2166,base.height,1f,0f)
            assertNotNull(PointerMapping.remote(local.first.toDouble(),local.second.toDouble(),base.width,base.height,geometry))
        }
    }
    @Test fun phoneScreenIdentityAndDisconnectPlan() {
        val outputs = listOf(RemoteOutput("HDMI-A-1",2560,1080,false),RemoteOutput("gliff-42",2504,1038,true))
        assertEquals("gliff-42",PhoneScreen.sessionOutput(outputs,2504,1038))
        val two = outputs+RemoteOutput("gliff-77",1920,1080,false)
        assertEquals("gliff-42",PhoneScreen.sessionOutput(two,2504,1038))
        assertNull(PhoneScreen.sessionOutput(two+RemoteOutput("gliff-78",2504,1038,false),2504,1038))
        assertNull(PhoneScreen.sessionOutput(listOf(RemoteOutput("HDMI-A-1",2560,1080,true)),2560,1080))
        assertEquals("3/gliff-42",PhoneScreen.workspaceIdentity(3,"gliff-42"))
        assertNull(PhoneScreen.workspaceIdentity(-98,"gliff-42")); assertNull(PhoneScreen.workspaceIdentity(3,"HDMI-A-1"))
        assertEquals("0xabc/gliff-42",PhoneScreen.windowIdentity("0xabc","gliff-42"))
        assertNull(PhoneScreen.windowIdentity("abc","gliff-42")); assertNull(PhoneScreen.windowIdentity("0xabc","gliff-42;x"))
        val state = RemoteDesktopState(emptyList(),outputs,listOf(RemoteWorkspace(3,"3","gliff-42"),RemoteWorkspace(2,"2","HDMI-A-1")),null,emptySet())
        assertTrue(PhoneScreen.shouldReturnFirst(true,"gliff-42",state))
        assertFalse(PhoneScreen.shouldReturnFirst(false,"gliff-42",state))
        assertFalse(PhoneScreen.shouldReturnFirst(true,null,state))
        assertFalse(PhoneScreen.shouldReturnFirst(true,"gliff-42",state.copy(workspaces = listOf(RemoteWorkspace(2,"2","HDMI-A-1")))))
        var runs = 0; val once = OneShot { runs++ }
        assertTrue(once.pending); assertTrue(once.fire()); assertFalse(once.fire()); assertFalse(once.pending); assertEquals(1,runs)
    }
    @Test fun settingsParseWithSafeDefaults() {
        assertEquals(DisplayMode.FIT,DisplayMode.parse(null)); assertEquals(DisplayMode.FILL,DisplayMode.parse("fill"))
        assertEquals(DisplayMode.PHONE,DisplayMode.parse("phone")); assertEquals(DisplayMode.PHONE,DisplayMode.parse(null,legacyPrivate = true))
        assertEquals(StreamQuality.AUTO,StreamQuality.parse(null)); assertEquals(StreamQuality.HD,StreamQuality.parse("1080p"))
        assertEquals(StreamQuality.AUTO,StreamQuality.parse("bogus"))
        assertTrue(StreamCeiling(3840,2160,"").contains(StreamCeiling(1920,1080,"")))
        assertFalse(StreamCeiling(1920,1080,"").contains(StreamCeiling(2560,1440,"")))
    }

    /** Minimal SPS writer: High profile, 4:2:0 8-bit, POC type 2, one reference, optional VUI max_dec_frame_buffering. */
    private fun sps(width: Int,height: Int,level: Int = 51,maxDecFrameBuffering: Int? = null): ByteArray {
        val bits = ArrayList<Int>()
        fun u(n: Int,v: Int) { for (i in n-1 downTo 0) bits += (v ushr i) and 1 }
        fun ue(v: Int) { val x = v+1; val len = 32-Integer.numberOfLeadingZeros(x); repeat(len-1) { bits += 0 }; u(len,x) }
        u(8,100); u(8,0); u(8,level); ue(0); ue(1); ue(0); ue(0); u(1,0); u(1,0)
        ue(0); ue(2); ue(1); u(1,0)
        val mbW = (width+15)/16; val mbH = (height+15)/16
        ue(mbW-1); ue(mbH-1); u(1,1); u(1,1)
        val cropRight = (mbW*16-width)/2; val cropBottom = (mbH*16-height)/2
        if (cropRight > 0 || cropBottom > 0) { u(1,1); ue(0); ue(cropRight); ue(0); ue(cropBottom) } else u(1,0)
        if (maxDecFrameBuffering == null) u(1,0) else {
            // VUI: no aspect, overscan, signal, chroma location, timing, HRDs or pic_struct; then the bitstream restriction.
            u(1,1); repeat(8) { u(1,0) }
            u(1,1); u(1,1); repeat(4) { ue(0) }; ue(0); ue(maxDecFrameBuffering)
        }
        u(1,1); while (bits.size % 8 != 0) bits += 0
        val rbsp = bits.chunked(8).map { it.fold(0) { a,b -> (a shl 1) or b } }
        val out = arrayListOf(0,0,0,1,0x67); var zeros = 0
        for (b in rbsp) { if (zeros >= 2 && b <= 3) { out += 3; zeros = 0 }; out += b; zeros = if (b == 0) zeros+1 else 0 }
        return ByteArray(out.size) { out[it].toByte() }
    }
    @Test fun spsBudgetAcceptsLargeLevel51StreamsWithoutVui() {
        // Gliff writes level 5.1 and no VUI; the level then bounds the decoded picture buffer.
        for ((w,h) in listOf(2560 to 1080,3440 to 1440,2560 to 1600,3840 to 2160,1882 to 794)) {
            val info = AvcSps.validate(sps(w,h),w,h)
            assertEquals(w,info.width); assertEquals(h,info.height)
        }
        // An explicit 16-frame DPB at 4K still exceeds the 128 MiB budget and is refused.
        assertThrows(IllegalArgumentException::class.java) { AvcSps.parse(sps(3840,2160,maxDecFrameBuffering = 16)) }
        assertEquals(3840,AvcSps.parse(sps(3840,2160,maxDecFrameBuffering = 4)).width)
        // Beyond the per-frame pixel limit is refused regardless of buffering.
        assertThrows(IllegalArgumentException::class.java) { AvcSps.parse(sps(4096,2304)) }
        assertEquals(184320,AvcSps.maxDpbMbs(51)); assertEquals(32768,AvcSps.maxDpbMbs(41))
    }
}
