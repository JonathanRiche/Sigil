package dev.omarchy.gliff

import org.junit.Assert.*
import org.junit.Test

/** Desktop audio packet/status parsing, decoder configuration and jitter logic, without a device. */
class DesktopAudioTest {
    private fun packet(sequence: Long, flags: Int = 0, opus: ByteArray = byteArrayOf(0xfc.toByte(),0xff.toByte(),0xfe.toByte())): ByteArray {
        val out = ByteArray(AudioPacket.HEADER+opus.size)
        for (i in 0 until 4) out[i] = (sequence shr (8*i) and 0xff).toByte()
        out[4] = flags.toByte(); opus.copyInto(out,AudioPacket.HEADER)
        return out
    }
    private fun parsed(sequence: Long, flags: Int = 0) = AudioPacket.parse(packet(sequence,flags))!!

    @Test fun packetHeaderIsLittleEndianWithFlags() {
        val p = AudioPacket.parse(packet(0xfffffffeL,AudioPacket.RESTART or AudioPacket.DISCONTINUITY,ByteArray(1275) { 7 }))!!
        assertEquals(0xfffffffeL,p.sequence)
        assertTrue(p.restart); assertTrue(p.discontinuity)
        assertEquals(5,p.opusOffset); assertEquals(1275,p.opusSize)
        val q = AudioPacket.parse(byteArrayOf(1,2,3,4,0,9))!!
        assertEquals(0x04030201L,q.sequence); assertFalse(q.restart); assertFalse(q.discontinuity); assertEquals(1,q.opusSize)
        // Constants match core/src/audio.rs.
        assertEquals(listOf(1,2,5,1275),listOf(AudioPacket.DISCONTINUITY,AudioPacket.RESTART,AudioPacket.HEADER,AudioPacket.MAX_OPUS))
    }

    @Test fun malformedPacketsAreRejected() {
        assertNull(AudioPacket.parse(null))
        assertNull(AudioPacket.parse(ByteArray(0)))
        assertNull(AudioPacket.parse(ByteArray(5)))                       // no Opus bytes
        assertNull(AudioPacket.parse(ByteArray(5+1276)))                  // longer than one Opus packet
        assertNull(AudioPacket.parse(packet(1,4)))                        // unknown flag
        assertNull(AudioPacket.parse(packet(1,0x80)))
        assertNotNull(AudioPacket.parse(ByteArray(5+1275)))
    }

    @Test fun statusEventsCarryStateRunAndFixedText() {
        val event = byteArrayOf(16,3,1,2,3,4) + "Desktop audio needs libopus on the desktop".toByteArray()
        assertEquals(AudioStatus.Status(AudioStatus.UNAVAILABLE,0x04030201L,"Desktop audio needs libopus on the desktop"),AudioStatus.parse(event))
        assertEquals("Needs libopus on the desktop",AudioStatus.reason("Desktop audio needs libopus on the desktop"))
        assertEquals(AudioStatus.Status(AudioStatus.STREAMING,7L,""),AudioStatus.parse(byteArrayOf(16,2,7,0,0,0)))
        assertEquals(0xffffffffL,AudioStatus.parse(byteArrayOf(16,2,-1,-1,-1,-1))!!.run)
        assertNull(AudioStatus.parse(byteArrayOf(16)))
        assertNull("the run is required",AudioStatus.parse(byteArrayOf(16,2,1,0,0)))
        assertNull(AudioStatus.parse(byteArrayOf(15,1,1,0,0,0)))
        assertNull(AudioStatus.parse(byteArrayOf(16,5,1,0,0,0)))
        assertEquals("ab",AudioStatus.parse(byteArrayOf(16,4,1,0,0,0,'a'.code.toByte(),10,'b'.code.toByte()))!!.text)
        // core/src/audio.rs State.
        assertEquals(listOf(0,1,2,3,4),listOf(AudioStatus.STOPPED,AudioStatus.STARTING,AudioStatus.STREAMING,AudioStatus.UNAVAILABLE,AudioStatus.FAILED))
    }

    @Test fun opusHeadDescribesTheHostStream() {
        val head = OpusStream.head(312)
        assertEquals(19,head.size)
        assertEquals("OpusHead",String(head,0,8,Charsets.US_ASCII))
        assertEquals(1,head[8].toInt()); assertEquals(2,head[9].toInt())
        assertEquals(312,(head[10].toInt() and 0xff) or ((head[11].toInt() and 0xff) shl 8))
        assertArrayEquals(byteArrayOf(0x80.toByte(),0xbb.toByte(),0,0),head.copyOfRange(12,16)) // 48000
        assertArrayEquals(byteArrayOf(0,0,0),head.copyOfRange(16,19))
        assertArrayEquals(byteArrayOf(0,0xb4.toByte(),0xc4.toByte(),0x04,0,0,0,0),OpusStream.nanos(OpusStream.SEEK_PREROLL_NS)) // 80 ms
        assertEquals(960,OpusStream.FRAME_SAMPLES)
    }

    // ---- Playout: simulated clocks, arrival patterns as measured on a real phone ----

    private class Played(val presentUs: Long, val sequence: Long, val latencyUs: Long, val skip: Boolean, val adjust: Int)
    private class Run(val playout: Playout, val played: List<Played>, val concealedAt: List<Long>) {
        fun after(us: Long) = played.filter { it.presentUs > us }
    }
    /**
     * A model of AudioPlayer: the track plays frames back to back on the phone's clock, which runs
     * [ppm] fast or slow against the desktop's; each frame is decided [pipelineUs] before it is heard
     * (track buffer and output path). Arrivals are (time, packet) on the phone's clock; [produced]
     * gives each sequence's desktop time, so latency is presentation minus production.
     */
    private fun simulate(arrivals: List<Pair<Long,AudioPacket>>, endUs: Long, produced: (Long) -> Long,
                         pipelineUs: Long = 20_000L, playout: Playout = Playout()): Run {
        val out = ArrayList<Played>(); val concealed = ArrayList<Long>()
        var a = 0; var position = 0L // frames written
        while (true) {
            val present = pipelineUs+position*1_000_000L/OpusStream.RATE
            val now = present-pipelineUs
            if (now > endUs) break
            while (a < arrivals.size && arrivals[a].first <= now) { playout.offer(arrivals[a].second,arrivals[a].first); a++ }
            position += when (val step = playout.next(present,now)) {
                is Playout.Step.Play -> {
                    out += Played(present,step.packet.sequence,present-produced(step.packet.sequence),step.skipped != null,step.adjust)
                    (OpusStream.FRAME+step.adjust).toLong()
                }
                is Playout.Step.Conceal -> { concealed += present; OpusStream.FRAME.toLong() }
                Playout.Step.Silence -> OpusStream.FRAME.toLong()
            }
        }
        return Run(playout,out,concealed)
    }
    /** Deterministic 0..[spanMs] ms of network jitter. */
    private fun noise(s: Long, spanMs: Long) = (s*7919L % (spanMs+1))*1000L
    /**
     * The desktop helper's real cadence: pw-record delivers 512-frame quanta (10.67 ms), re-framed to
     * 480, so packet s leaves when the quantum completing it does (one quantum in 16 carries two).
     */
    private fun emitted(s: Long) = ((s+1)*480+511)/512*512*1_000_000L/OpusStream.RATE
    /** Packets in order, as TCP and the core's ring deliver them: none overtakes an earlier one. */
    private fun stream(count: Long, arrival: (Long) -> Long, flags: (Long) -> Int = { if (it == 0L) AudioPacket.RESTART else 0 }): List<Pair<Long,AudioPacket>> {
        var last = Long.MIN_VALUE
        return (0L until count).map { s -> last = maxOf(last,arrival(s)); last to parsed(s,flags(s)) }
    }
    /** The access point stops for [lengthUs] every [everyUs] (from [firstUs]); held packets arrive together when it resumes. */
    private fun stalls(t: Long, everyUs: Long, lengthUs: Long, firstUs: Long = everyUs): Long {
        if (t < firstUs) return t
        val k = (t-firstUs) % everyUs
        return if (k < lengthUs) t-k+lengthUs else t
    }

    @Test fun steadyMeasuredJitterPlaysWithoutAnyCorrectionAtLowLatency() {
        // Measured: host cadence above, network p90 13 ms; 10 minutes.
        val count = 60_000L
        val run = simulate(stream(count,{ s -> emitted(s)+3_000L+noise(s,10) }),count*10_000L,{ it*10_000L })
        // After the first minute, while the start-up target eases down (0.2 ms/s) to what was measured.
        val settled = run.after(70_000_000L)
        val latency = settled.map { it.latencyUs }
        println("steady: ${run.playout.concealed} concealed, ${run.playout.skips} skips, ${run.playout.adjustments} adjusted frames, " +
            "latency ${latency.min()/1000}..${latency.max()/1000} ms, target ${run.playout.target(count*10_000L)/1000} ms")
        assertEquals(0L,run.playout.concealed); assertEquals(0L,run.playout.skips); assertEquals(0L,run.playout.late)
        // Latency here counts from the start of each 10 ms frame's capture, so includes 10 ms of framing.
        assertTrue("latency well under 100 ms: ${latency.max()}",latency.max() <= 70_000L)
        assertTrue("latency steady",latency.max()-latency.min() <= 5_000L)
        // Adjustments happen while the start-up target eases down (about 500 samples), then hardly at all.
        assertTrue("sample adjustments are rare once settled",settled.count { it.adjust != 0 } <= 20)
        assertTrue("and sparse: never two within 8 frames",run.played.zipWithNext().none { (a,b) -> a.adjust != 0 && b.adjust != 0 })
    }

    @Test fun recurringAccessPointStallsAreCoveredAfterTwoAndOneOffsAreConcealed() {
        // Measured on the owner's Wi-Fi: the access point goes quiet for ~140 ms every 10 s, and about
        // once a minute for ~300 ms; held packets then arrive in one burst. 5 minutes.
        val count = 30_000L
        val arrival = { s: Long ->
            val t = emitted(s)+3_000L+noise(s,10)
            val big = stalls(t,60_000_000L,300_000L,35_000_000L)
            if (big != t) big else stalls(t,10_000_000L,140_000L,5_000_000L)
        }
        val run = simulate(stream(count,arrival),count*10_000L,{ it*10_000L })
        val episodes = run.concealedAt.filterIndexed { i, t -> i == 0 || t-run.concealedAt[i-1] > 30_000L }
        val settled = run.after(30_000_000L)
        println("AP stalls: concealment episodes at ${episodes.map { it/1_000_000.0 }} s (${run.playout.concealed} frames), ${run.playout.skips} skips, " +
            "${run.playout.holds} holds, latency after 30 s ${settled.minOf { it.latencyUs }/1000}..${settled.maxOf { it.latencyUs }/1000} ms, " +
            "target ${run.playout.target(count*10_000L)/1000} ms")
        // The first two 140 ms stalls are concealed (they are what is measured), the third grows the
        // delay by holding while it is concealed; from then on they are covered.
        assertTrue("140 ms stalls stop costing anything after the third: $episodes",episodes.filter { it > 26_000_000L }.all { it % 60_000_000L in 34_900_000L..35_500_000L })
        assertTrue("one episode per stall",episodes.size <= 3+5)
        // The 300 ms stalls exceed what is worth covering: concealed, each as one short episode.
        val big = run.concealedAt.filter { it > 30_000_000L }
        assertTrue("each 300 ms stall costs only its uncovered part (~150 ms): ${big.size} frames",big.size <= 5*16)
        assertEquals("no whole-frame corrections",0L,run.playout.skips)
        assertTrue("latency covers the stall but stays bounded: ${settled.maxOf { it.latencyUs }}",settled.all { it.latencyUs in 140_000L..210_000L })
        assertTrue("latency steady",settled.maxOf { it.latencyUs }-settled.minOf { it.latencyUs } <= 10_000L)
    }

    @Test fun aRestartSeededWithTheLastRunsCoverConcealsNoStallFromTheStart() {
        // Audio restarts (resume, a toggle): the player hands over what the last run covered.
        val first = simulate(stream(6000,{ s -> stalls(emitted(s)+3_000L+noise(s,10),10_000_000L,140_000L,5_000_000L) }),60_000_000L,{ it*10_000L })
        val seeded = Playout(initialCoverUs = first.playout.coverUs)
        val again = simulate(stream(6000,{ s -> stalls(emitted(s)+3_000L+noise(s,10),10_000_000L,140_000L,5_000_000L) }),60_000_000L,{ it*10_000L },playout = seeded)
        println("seeded restart: cover ${first.playout.coverUs/1000} ms handed over; concealed ${again.playout.concealed} frames (first run ${first.playout.concealed})")
        assertTrue(first.playout.coverUs >= 130_000L)
        assertEquals("no stall concealed after a seeded start",0L,again.playout.concealed)
        assertEquals(0L,again.playout.skips)
    }

    @Test fun aLongOneOffStallIsConcealedThenPlaybackIsBackAtOnceWithoutRaisingTheTarget() {
        // 20 s steady; 3 s with nothing; the core then hands over the newest 32 packets at once (the
        // first flagged as a discontinuity: its ring and age filter dropped the rest); then steady.
        val arrivals = ArrayList<Pair<Long,AudioPacket>>()
        val on = { s: Long -> emitted(s)+3_000L+noise(s,10) }
        for (s in 0L until 2000L) arrivals += on(s) to parsed(s,if (s == 0L) AudioPacket.RESTART else 0)
        for (s in 2269L until 2301L) arrivals += 23_005_000L to parsed(s,if (s == 2269L) AudioPacket.DISCONTINUITY else 0)
        for (s in 2301L until 5000L) arrivals += on(s) to parsed(s)
        val playout = Playout()
        val run = simulate(arrivals.sortedBy { it.first },50_000_000L,{ it*10_000L },playout = playout)
        val before = run.played.filter { it.presentUs in 15_000_000L..19_000_000L }.maxOf { it.latencyUs }
        val after = run.after(23_100_000L)
        println("one-off stall: latency before ${before/1000} ms, first after ${after.first().sequence} at ${after.first().latencyUs/1000} ms, " +
            "concealed ${run.playout.concealed} frames in ${run.playout.concealments} episodes, target after ${playout.target(50_000_000L)/1000} ms")
        assertEquals("one episode: the stall",1L,run.playout.concealments)
        assertTrue("back at the same latency at once",after.all { it.latencyUs <= before+10_000L })
        assertTrue("the target is unchanged",playout.target(50_000_000L) <= before)
        assertEquals(0L,run.playout.skips)
    }

    @Test fun adjustmentsFollowTheErrorWhenAHoldCarriesItAcross() {
        // Seen on the phone: the target rose after two stalls, frames were lengthened towards it, and
        // the holds of the next stall carried the delay past the target in one go. The adjustment must
        // turn round at once (it kept lengthening, and whole-frame skips fought it every 5 s).
        val count = 9000L
        val arrival = { s: Long -> stalls(emitted(s)+3_000L+noise(s,10),10_000_000L,140_000L,5_000_000L) }
        val run = simulate(stream(count,arrival),count*10_000L,{ it*10_000L })
        val wrong = run.played.count { p -> (p.adjust > 0 && p.latencyUs > run.playout.target(count*10_000L)+20_000L) }
        val settled = run.after(40_000_000L)
        println("hold overshoot: ${run.playout.skips} skips, $wrong frames lengthened while far too late, latency after 40 s " +
            "${settled.minOf { it.latencyUs }/1000}..${settled.maxOf { it.latencyUs }/1000} ms")
        assertEquals(0,wrong)
        assertEquals(0L,run.playout.skips)
        assertTrue(settled.maxOf { it.latencyUs }-settled.minOf { it.latencyUs } <= 10_000L)
    }

    @Test fun clockDriftOf100PpmIsAbsorbedBySampleAdjustmentsOnlyFor30Minutes() {
        val count = 30L*60*100
        for (ppm in listOf(-100.0,100.0)) {
            // The desktop's clock runs fast or slow against the phone's.
            val produced = { s: Long -> (s*10_000.0*(1+ppm/1e6)).toLong() }
            val run = simulate(stream(count,{ s -> (emitted(s)*(1+ppm/1e6)).toLong()+3_000L+noise(s,10) }),produced(count-1),produced)
            val latency = run.after(70_000_000L).map { it.latencyUs }
            val shorter = run.played.count { it.adjust < 0 }; val longer = run.played.count { it.adjust > 0 }
            println("drift $ppm ppm: $shorter shorter / $longer longer frames, ${run.playout.skips} skips, ${run.playout.concealed} concealed, " +
                "latency ${latency.min()/1000}..${latency.max()/1000} ms")
            assertEquals(0L,run.playout.concealed); assertEquals(0L,run.playout.skips)
            // 30 min x 100 ppm = 180 ms = 8640 samples, one sample per adjusted frame, in one direction.
            val (one,other) = if (ppm > 0) longer to shorter else shorter to longer
            assertTrue("about 8640 one-sample adjustments: $one",one in 7_000..10_500)
            assertTrue("hardly any the other way: $other",other <= one/20)
            assertTrue("latency stays put",latency.max()-latency.min() <= 10_000L)
        }
    }

    @Test fun aBurstyStartSettlesWithFewCorrections() {
        // Measured: the first packets of a session arrive up to ~140 ms late, in bursts, while the SSH
        // channel and capture start; the true on-time reference only appears later.
        val run = simulate(stream(9000,{ s -> val t = emitted(s)+3_000L+noise(s,10); if (s < 40) maxOf(t,400_000L-s*2_000L) else t }),90_000_000L,{ it*10_000L })
        val settled = run.after(70_000_000L).map { it.latencyUs }
        println("bursty start: ${run.playout.skips} skips, ${run.playout.concealed} concealed, latency after 5 s ${settled.min()/1000}..${settled.max()/1000} ms")
        assertTrue("a few whole-frame skips at most",run.playout.skips <= 3)
        assertTrue("settled low",settled.max() <= 70_000L)
    }

    @Test fun latePacketsAreDiscardedAndOverdueOnesDroppedAtStart() {
        val playout = Playout()
        val produced = { s: Long -> s*10_000L }
        // A 5 s steady start.
        val arrivals = (0L until 500L).map { s -> produced(s)+3_000L to parsed(s,if (s == 0L) AudioPacket.RESTART else 0) }.toMutableList()
        // Packet 500 is 200 ms late (out of order, which the core never delivers, but the playout must
        // not care): its frame is concealed, the packet discarded when it comes.
        arrivals += produced(500)+200_000L to parsed(500)
        for (s in 501L until 700L) arrivals += produced(s)+3_000L to parsed(s)
        // An early duplicate is dropped.
        arrivals += produced(600)+3_000L to parsed(600)
        val run = simulate(arrivals.sortedBy { it.first },7_000_000L,produced,playout = playout)
        assertEquals(1L,playout.concealed); assertEquals(1L,playout.late)
        assertFalse(run.played.any { it.sequence == 500L })
        assertEquals((run.played.first().sequence..run.played.last().sequence).filter { it != 500L },run.played.map { it.sequence })
        assertEquals("the duplicate",1L+run.played.first().sequence,playout.dropped)
    }

    @Test fun firstPlayResetsTheDecoderAndRestartsAreRateLimited() {
        val playout = Playout()
        var now = 0L
        fun feed(from: Long, to: Long, flags: (Long) -> Int) { for (s in from until to) { playout.offer(parsed(s - from,flags(s - from)),now); now += 10_000L } }
        fun nextPlay(): Playout.Step.Play { repeat(200) { val step = playout.next(now+20_000L,now); now += 10_000L; if (step is Playout.Step.Play) return step }; throw AssertionError("no play") }
        feed(0,60) { if (it == 0L) AudioPacket.RESTART else 0 }
        val first = nextPlay()
        assertTrue(first.reset); assertTrue(first.fadeIn)
        assertFalse(nextPlay().reset)
        now += 2_000_000L
        feed(0,60) { if (it == 0L) AudioPacket.RESTART else 0 }
        val again = nextPlay()
        assertTrue("a believed restart recreates the decoder",again.reset)
        now += 200_000L
        feed(0,60) { if (it == 0L) AudioPacket.RESTART else 0 }
        val churn = nextPlay()
        assertFalse("restarts closer than a second do not",churn.reset); assertTrue("but the new stream fades in",churn.fadeIn)
    }

    @Test fun aMidStreamStartWarmsTheDecoderOnThePacketsBeforeIt() {
        // Seen on the phone: a fresh decoder starting at packet 27 of a stream popped at +30 dB.
        val playout = Playout(); var now = 0L
        for (s in 0L until 40L) { playout.offer(parsed(s,if (s == 0L) AudioPacket.RESTART else 0),now); now += 2_000L } // a burst
        now = 700_000L
        var first: Playout.Step.Play? = null
        while (first == null && now < 2_000_000L) { val step = playout.next(now+30_000L,now); if (step is Playout.Step.Play) first = step; now += 10_000L }
        val start = first!!
        assertTrue(start.packet.sequence > 2)
        assertEquals(listOf(start.packet.sequence-3,start.packet.sequence-2,start.packet.sequence-1),start.preroll.map { it.sequence })
        playout.offer(parsed(start.packet.sequence+1),now)
        assertTrue("only once",(playout.next(now+30_000L,now) as Playout.Step.Play).preroll.isEmpty())
        // A stream's own first packet needs none.
        val fresh = Playout(); fresh.offer(parsed(0,AudioPacket.RESTART),0L)
        var step: Playout.Step = Playout.Step.Silence; var t = 0L
        while (step !is Playout.Step.Play) { t += 10_000L; fresh.offer(parsed(t/10_000L),t); step = fresh.next(t+30_000L,t) }
        assertTrue((step as Playout.Step.Play).preroll.all { it.sequence < step.packet.sequence })
    }

    @Test fun capacityIsAHardBoundAndClearForgetsEverything() {
        val playout = Playout()
        for (s in 0L until 1000L) playout.offer(parsed(s),0L)
        assertEquals(64,playout.size)
        assertEquals(936L,playout.dropped)
        playout.clear()
        assertEquals(0,playout.size); assertFalse(playout.started)
    }

    @Test fun slotMaximaGiveTheKthHighestRecentSecond() {
        val m = SlotMaxima()
        m.add(0,5); m.add(500_000,9); m.add(1_200_000,7); m.add(2_100_000,300); m.add(3_000_000,8)
        assertEquals(300L,m.highest(3_000_000,1)); assertEquals(9L,m.highest(3_000_000,2)); assertEquals(8L,m.highest(3_000_000,3))
        assertEquals("ignores what exceeds the limit",9L,m.highest(3_000_000,1,limit = 100))
        assertNull(m.highest(200_000_000,1))
    }

    @Test fun reversedFrameStartsWhereTheFrameEnded() {
        val frame = ShortArray(8) { it.toShort() } // frames (0,1) (2,3) (4,5) (6,7)
        assertArrayEquals(shortArrayOf(6,7,4,5,2,3,0,1),Pcm.reversed(frame))
    }

    @Test fun resampleChangesLengthByOneSampleKeepingEnds() {
        val frame = ShortArray(OpusStream.FRAME_SAMPLES) { i -> (i/2*10).toShort() }
        val longer = Pcm.resample(frame,OpusStream.FRAME+1); val shorter = Pcm.resample(frame,OpusStream.FRAME-1)
        assertEquals(2*(OpusStream.FRAME+1),longer.size); assertEquals(2*(OpusStream.FRAME-1),shorter.size)
        assertEquals(frame[0],longer[0]); assertEquals(frame[frame.size-1],longer[longer.size-1]); assertEquals(frame[frame.size-1],shorter[shorter.size-1])
        for (i in 2 until longer.size step 2) assertTrue(longer[i] >= longer[i-2])
        assertEquals(longer[10],longer[11])
        assertSame(frame,Pcm.resample(frame,OpusStream.FRAME))
    }

    @Test fun crossfadeStartsLikeOneFrameAndEndsLikeTheOther() {
        val from = ShortArray(OpusStream.FRAME_SAMPLES) { 10000 }; val to = ShortArray(OpusStream.FRAME_SAMPLES) { -10000 }
        val out = Pcm.crossfade(from,to)
        assertEquals(OpusStream.FRAME_SAMPLES,out.size)
        assertTrue(out[0] > 9900); assertEquals(out[0],out[1])
        assertTrue(out[out.size-1] < -9900)
        for (i in 2 until out.size step 2) assertTrue(out[i] <= out[i-2])
        // A shorter "from" crossfades over its length; the rest of "to" follows unchanged.
        val partial = Pcm.crossfade(ShortArray(4) { 100 },ShortArray(8) { -100 })
        assertEquals(8,partial.size); assertEquals((-100).toShort(),partial[7]); assertTrue(partial[0] > 0)
    }

    @Test fun fadesRampStereoFramesToAndFromSilence() {
        val frame = ShortArray(OpusStream.FRAME_SAMPLES) { 10000 }
        Pcm.fadeOut(frame)
        assertEquals(frame[0],frame[1])
        assertTrue(frame[0] > 9900)
        assertEquals(0.toShort(),frame[frame.size-1]); assertEquals(0.toShort(),frame[frame.size-2])
        for (i in 2 until frame.size step 2) assertTrue(frame[i] <= frame[i-2])
        val rise = ShortArray(OpusStream.FRAME_SAMPLES) { -10000 }
        Pcm.fadeIn(rise)
        assertEquals(0.toShort(),rise[0]); assertEquals(0.toShort(),rise[1])
        assertTrue(rise[rise.size-1] < -9900)
        val short = ShortArray(1) { 5 }
        Pcm.fadeIn(short)
        assertEquals(5.toShort(),short[0])
    }
}
