package dev.omarchy.gliff

import org.junit.Assert.*
import org.junit.Test
import java.util.zip.GZIPInputStream

/**
 * Replays packet arrivals recorded on a real phone (Galaxy Z Fold, Tailscale over home Wi-Fi whose
 * access point goes quiet for ~140 ms every 10 s, and sometimes for 250..570 ms) through the playout
 * logic, so the design is judged on measured input, not idealised streams. The old jitter buffer is
 * replayed on the same input for comparison.
 */
class DesktopAudioReplayTest {
    private class Arrival(val us: Long, val sequence: Long, val restart: Boolean)
    /** Recorded arrivals: microseconds and sequence numbers since the previous packet, one per line. */
    private fun load(name: String): List<Arrival> {
        val text = GZIPInputStream(javaClass.getResourceAsStream(name) ?: error("missing $name")).bufferedReader().readText()
        var t = 0L; var s = 0L; var first = true
        return text.lineSequence().filter { it.isNotBlank() && !it.startsWith("#") }.map { line ->
            val (dt,ds) = line.split(',').map { it.toLong() }
            t += dt; s = (s+ds) and 0xffffffffL
            Arrival(t,s,first).also { first = false }
        }.toList()
    }
    private fun packet(a: Arrival): AudioPacket {
        val bytes = ByteArray(AudioPacket.HEADER+3)
        for (i in 0 until 4) bytes[i] = (a.sequence shr (8*i) and 0xff).toByte()
        bytes[4] = if (a.restart) AudioPacket.RESTART.toByte() else 0
        bytes[5] = 0xfc.toByte(); bytes[6] = 0xff.toByte(); bytes[7] = 0xfe.toByte()
        return AudioPacket.parse(bytes)!!
    }
    /** The on-time reference used to state latency: the smallest arrival offset of the surrounding 20 s. */
    private fun onTime(arrivals: List<Arrival>): (Long) -> Long {
        val offsets = arrivals.map { it.us-(it.sequence-arrivals[0].sequence)*10_000L }
        val bySequence = HashMap<Long,Int>(); arrivals.forEachIndexed { i, a -> bySequence[a.sequence] = i }
        return { sequence ->
            val i = bySequence[sequence] ?: error("no $sequence")
            var min = Long.MAX_VALUE; var j = i
            while (j >= 0 && arrivals[i].us-arrivals[j].us <= 20_000_000L) { min = minOf(min,offsets[j]); j-- }
            min+(sequence-arrivals[0].sequence)*10_000L
        }
    }

    private class Result(val minutes: Double, val concealedMs: Long, val episodes: Int, val skips: Long, val adjusted: Long,
                         val latencies: List<Long>, val target: Long) {
        fun percentile(q: Double) = latencies.sorted().let { it[minOf(it.size-1,(q*it.size).toInt())] }/1000
        override fun toString() = "concealed %.0f ms/min in %.1f episodes/min, %d skips, %d adjusted frames, latency after 60 s p50 %d p99 %d max %d ms, target %d ms".format(
            concealedMs/minutes,episodes/minutes,skips,adjusted,percentile(.5),percentile(.99),latencies.max()/1000,target/1000)
    }
    /**
     * The player: frames are heard back to back from the first arrival plus [pipelineUs]; each is
     * decided [pipelineUs] before it is heard, or earlier within a burst of [burstFrames] (a mixed track,
     * as over Bluetooth, takes whole mixer periods at once).
     */
    private fun replay(arrivals: List<Arrival>, pipelineUs: Long, burstFrames: Int = 1, playout: Playout = Playout()): Result {
        val onTime = onTime(arrivals)
        val start = arrivals[0].us+pipelineUs
        var position = 0L; var frame = 0L; var a = 0
        val latencies = ArrayList<Long>(); val concealedAt = ArrayList<Long>()
        val end = arrivals.last().us
        while (true) {
            val present = start+position*1_000_000L/OpusStream.RATE
            val now = present-pipelineUs-(frame % burstFrames)*10_000L
            if (now > end) break
            frame++
            while (a < arrivals.size && arrivals[a].us <= now) { playout.offer(packet(arrivals[a]),arrivals[a].us); a++ }
            position += when (val step = playout.next(present,now)) {
                is Playout.Step.Play -> {
                    if (present-start > 60_000_000L) latencies += present-onTime(step.packet.sequence)
                    (OpusStream.FRAME+step.adjust).toLong()
                }
                is Playout.Step.Conceal -> { concealedAt += present; OpusStream.FRAME.toLong() }
                Playout.Step.Silence -> OpusStream.FRAME.toLong()
            }
        }
        val episodes = concealedAt.filterIndexed { i, t -> i == 0 || t-concealedAt[i-1] > 30_000L }.size
        return Result((end-arrivals[0].us)/60e6,playout.concealed*10,episodes,playout.skips,playout.adjustments,latencies,playout.target(end))
    }
    /** The old jitter buffer, taking one frame every 10 ms. Its latency here excludes its 20 ms decode-ahead and 120 ms track. */
    private fun replayLegacy(arrivals: List<Arrival>): String {
        val jitter = LegacyJitterBuffer(); val onTime = onTime(arrivals)
        var a = 0; var now = arrivals[0].us; var extra = false; val latencies = ArrayList<Long>()
        while (now <= arrivals.last().us) {
            while (a < arrivals.size && arrivals[a].us <= now) { jitter.offer(packet(arrivals[a]),arrivals[a].us); a++ }
            if (extra) extra = false
            else when (val next = jitter.next(now)) {
                is LegacyJitterBuffer.Next.Play -> { if (next.stretch) extra = true; if (now-arrivals[0].us > 60_000_000L) latencies += now-onTime(next.packet.sequence) }
                else -> {}
            }
            now += 10_000L
        }
        val minutes = (arrivals.last().us-arrivals[0].us)/60e6
        val sorted = latencies.sorted()
        return "underruns %.1f/min, skips %.1f/min, stretches %.1f/min (corrections %.1f/min), buffer delay after 60 s p50 %d ms (+140 ms decode-ahead and track on the phone)".format(
            jitter.underruns/minutes,jitter.skips/minutes,jitter.stretches/minutes,(jitter.skips+jitter.stretches)/minutes,sorted[sorted.size/2]/1000)
    }

    private val traces = listOf("arrivals-fold-idle-303s.txt.gz","arrivals-fold-idle-busy-279s.txt.gz")

    @Test fun recordedPhoneArrivalsOnTheSpeaker() {
        for (name in traces) {
            val arrivals = load(name)
            val speaker = replay(arrivals,34_000L)
            println("$name (${arrivals.size} packets)\n  old jitter buffer: ${replayLegacy(arrivals)}\n  playout, speaker (fast track, 34 ms): $speaker")
            assertEquals("never a whole-frame correction",0L,speaker.skips)
            // The access point's recurring ~140 ms stalls are covered after the first minute's learning;
            // what remains are the longer stalls (250..570 ms) the 160 ms cover cap does not buy.
            assertTrue("latency stays under 210 ms: $speaker",speaker.latencies.max() <= 210_000L)
            assertTrue("concealment under 1.5 s a minute: $speaker",speaker.concealedMs/speaker.minutes < 1_500)
            assertTrue("sample adjustments are sparse",speaker.adjusted < arrivals.size/8)
        }
    }

    @Test fun recordedPhoneArrivalsOverBluetooth() {
        // A mixed track (performance mode none): ~200 ms from deciding a frame to hearing it, mixer
        // periods of 20 ms taken at once. The output path's own latency must not eat the network cover.
        for (name in traces) {
            val arrivals = load(name)
            val speaker = replay(arrivals,34_000L)
            val bluetooth = replay(arrivals,200_000L,burstFrames = 2)
            println("$name\n  playout, Bluetooth (mixed track, 200 ms, 20 ms bursts): $bluetooth")
            assertEquals(0L,bluetooth.skips)
            assertTrue("no worse than the speaker: $bluetooth vs $speaker",bluetooth.concealedMs <= speaker.concealedMs+200)
            assertTrue("latency is the route's plus the same cover",bluetooth.percentile(.5) in speaker.percentile(.5)+150..speaker.percentile(.5)+190)
        }
    }

    @Test fun coverCapTradesLatencyForDropoutsOnRecordedArrivals() {
        // Not a design assertion: the numbers behind the choice of 160 ms (see the report).
        for (name in traces) {
            val arrivals = load(name)
            println(name)
            for (cap in listOf(40_000L,80_000L,120_000L,160_000L,250_000L)) println("  cover cap ${cap/1000} ms: ${replay(arrivals,34_000L,playout = Playout(maxCoverUs = cap))}")
        }
    }
}
