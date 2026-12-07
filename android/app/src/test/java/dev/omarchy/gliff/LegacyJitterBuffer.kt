package dev.omarchy.gliff

// The jitter buffer that played desktop audio before the playout buffer replaced it (2026-11-12), kept
// in the tests only, so replays of recorded phone traces compare both designs on identical input.

/**
 * Adaptive jitter buffer of encoded 10 ms packets. Clock-driven (microseconds, passed in) so it is
 * unit-tested with simulated time; not thread-safe, owned by the decode thread.
 *
 * It controls playout delay rather than queue length, which swings with every burst. Each sequence
 * number is 10 ms of desktop time, so `arrival - sequence x 10 ms` is constant for punctual packets;
 * its minimum over the last [FLOOR_WINDOW_US] is the on-time reference (following clock drift), a
 * packet's excess over it is its lateness, and `now - (reference + sequence x 10 ms)` when a packet
 * is taken for playback is its delay.
 *
 * The target delay is the worst lateness of the last [PEAK_WINDOW_US] plus [MARGIN_US], plus a
 * phone-side margin that real AudioTrack underruns raise ([trackUnderrun]) and calm periods lower,
 * within [minTargetUs]..[maxTargetUs]. Lateness above [OUTAGE_US], or around a discontinuity from
 * the core, is an outage (a network stall, video back-pressure, a capture restart), not jitter: it
 * never raises the target, so a stall cannot ratchet latency up.
 *
 * The delay (smoothed) is steered to the target by one 10 ms frame at a time: when it is too high a
 * packet is decoded but crossfaded away ([Next.Play.skipped]); when too low one extra crossfaded
 * frame is played ([Next.Play.stretch]). Corrections are rate-limited (one per 100 ms, or one per
 * 30 ms when far too high) and have a dead band, so clock drift (one frame per ~100 s at 100 ppm) and
 * the excess after a stall are absorbed smoothly, without large jumps or oscillation. Running dry is
 * an underrun: playback fades out and restarts once the oldest packet is due, dropping any that are
 * already too old (the output is silent then, so nothing clicks).
 */
class LegacyJitterBuffer(val minTargetUs: Long = 20_000L, val initialTargetUs: Long = 40_000L, val maxTargetUs: Long = 150_000L,
    private val capacity: Int = 64) {
    sealed class Next {
        /** Nothing to play yet: write nothing, ask again shortly. */
        object Wait : Next()
        /** Ran dry while playing: fade out what was playing, then wait. */
        object Underrun : Next()
        /**
         * Decode and play [packet]. [reset]: start a fresh decoder first. [gap]: audio before it was
         * skipped (fade in). [skipped]: decode this packet first and crossfade it into [packet] as one
         * frame (10 ms less delay). [stretch]: play one extra crossfaded frame before [packet] (10 ms more).
         */
        class Play(val packet: AudioPacket, val reset: Boolean, val gap: Boolean,
            val skipped: AudioPacket? = null, val stretch: Boolean = false) : Next()
    }
    /** [reset]: this packet starts a stream whose decoder must be fresh. */
    private class Entry(val packet: AudioPacket, val position: Long, val reset: Boolean)
    private val queue = ArrayDeque<Entry>()
    private val floor = WindowExtreme(FLOOR_WINDOW_US,10,false)
    private val peak = WindowExtreme(PEAK_WINDOW_US,10,true)
    private var lastSequence = -1L
    private var position = 0L
    /** The latest on-time reference, for when nothing arrived within the floor window. */
    private var reference = 0L
    /** Lateness is not taken as jitter until then (after a start, restart or outage). */
    private var quietUntil = Long.MIN_VALUE
    /** The initial target holds until then, while there is little to measure. */
    private var seededUntil = Long.MIN_VALUE
    private var phoneMarginUs = 0L
    private var phoneMarginAt = 0L
    private var lastRestart = Long.MIN_VALUE
    private var believed = true
    private var smoothed = 0L
    private var sinceCorrection = 0
    var primed = false; private set
    var underruns = 0L; private set
    var dropped = 0L; private set
    var played = 0L; private set
    var skips = 0L; private set
    var stretches = 0L; private set
    var outages = 0L; private set
    var trackUnderruns = 0L; private set
    /** A dropped packet carried a decoder reset that the next played packet must apply. */
    private var pendingReset = false
    private var pendingGap = false
    val size get() = queue.size
    /** Smoothed delay of what is playing now, in µs (0 when not playing). */
    val delayUs get() = if (primed) smoothed else 0L

    fun target(nowUs: Long): Long {
        while (phoneMarginUs > 0 && nowUs-phoneMarginAt >= PHONE_RELAX_US) { phoneMarginUs -= FRAME_US; phoneMarginAt += PHONE_RELAX_US }
        var jitter = (peak.get(nowUs) ?: 0L)+MARGIN_US
        if (seededUntil == Long.MIN_VALUE || nowUs < seededUntil) jitter = maxOf(jitter,initialTargetUs)
        return (jitter+phoneMarginUs).coerceIn(minTargetUs,maxTargetUs)
    }

    fun offer(packet: AudioPacket, nowUs: Long) {
        if (packet.restart) {
            // A new encoder stream: its sequence starts afresh. A host restarting faster than once
            // a second is not believed: the queue still restarts, but the decoder is not recreated.
            believed = lastRestart == Long.MIN_VALUE || nowUs-lastRestart >= RESTART_SPACING_US
            lastRestart = nowUs
            dropped += queue.size; queue.clear(); primed = false
            pendingReset = false; pendingGap = !believed
            lastSequence = -1L; floor.clear(); quietUntil = nowUs+SETTLE_US
            if (seededUntil == Long.MIN_VALUE) seededUntil = nowUs+PEAK_WINDOW_US
        }
        position = if (lastSequence < 0) 0L else position+(packet.sequence-lastSequence).toInt()
        lastSequence = packet.sequence
        if (seededUntil == Long.MIN_VALUE) { seededUntil = nowUs+PEAK_WINDOW_US; quietUntil = nowUs+SETTLE_US }
        val offset = nowUs-position*FRAME_US
        floor.add(nowUs,offset)
        reference = floor.get(nowUs) ?: offset
        val lateness = offset-reference
        if (packet.discontinuity || lateness > OUTAGE_US) {
            if (nowUs >= quietUntil) outages++
            quietUntil = nowUs+SETTLE_US
        } else if (nowUs >= quietUntil) peak.add(nowUs,lateness)
        queue.addLast(Entry(packet,position,packet.restart && believed))
        while (queue.size > capacity) drop()
    }

    /** The AudioTrack itself ran dry while it had audio to play (the phone was late, not the network). */
    fun trackUnderrun(nowUs: Long) {
        trackUnderruns++
        phoneMarginUs = minOf(phoneMarginUs+FRAME_US,MAX_PHONE_MARGIN_US); phoneMarginAt = nowUs
    }

    private fun delay(entry: Entry, nowUs: Long) = nowUs-((floor.get(nowUs) ?: reference)+entry.position*FRAME_US)

    /** Called whenever the player can take one more 10 ms frame. */
    fun next(nowUs: Long): Next {
        if (queue.isEmpty()) {
            if (!primed) return Next.Wait
            primed = false; underruns++
            return Next.Underrun
        }
        val target = target(nowUs)
        if (!primed) {
            // Start (again) once the oldest packet is due; packets already overdue are dropped
            // so playback starts at the target delay, not behind it.
            if (delay(queue.first(),nowUs) < target) return Next.Wait
            while (queue.size > 1 && delay(queue[1],nowUs) >= target) drop()
            primed = true; smoothed = delay(queue.first(),nowUs); sinceCorrection = 0
            return play(queue.removeFirst())
        }
        val entry = queue.removeFirst()
        smoothed += (delay(entry,nowUs)-smoothed)/SMOOTHING
        val excess = smoothed-target
        sinceCorrection++
        val plain = !pendingReset && !pendingGap && entry.packet.flags == 0
        if (excess > DEAD_BAND_US && plain && queue.isNotEmpty() && queue.first().packet.flags == 0 &&
            sinceCorrection >= (if (excess > FAST_US) FAST_SPACING else SPACING)) {
            val next = queue.removeFirst()
            skips++; smoothed -= FRAME_US; sinceCorrection = 0; played++
            return Next.Play(next.packet,false,false,skipped = entry.packet)
        }
        if (excess < -DEAD_BAND_US && plain && sinceCorrection >= SPACING) {
            stretches++; smoothed += FRAME_US; sinceCorrection = 0; played++
            return Next.Play(entry.packet,false,false,stretch = true)
        }
        return play(entry)
    }
    private fun play(entry: Entry): Next.Play {
        val packet = entry.packet
        val play = Next.Play(packet,entry.reset || pendingReset,packet.discontinuity || pendingGap)
        pendingReset = false; pendingGap = false
        played++
        return play
    }
    /** Forget everything queued, for example while audio focus is lost. The next packet re-primes. */
    fun clear() { if (queue.isNotEmpty()) pendingGap = true; dropped += queue.size; queue.clear(); primed = false }
    private fun drop() {
        val oldest = queue.removeFirst()
        dropped++; pendingGap = true
        if (oldest.reset) pendingReset = true
    }
    companion object {
        const val FRAME_US = 10_000L
        /** On-time reference: smallest offset over this window. */
        const val FLOOR_WINDOW_US = 5_000_000L
        /** Jitter estimate: worst lateness over this window, so the target falls 10 s after conditions improve. */
        const val PEAK_WINDOW_US = 10_000_000L
        /** Added to the measured jitter: the decode thread's poll cadence and the track's pull bursts. */
        const val MARGIN_US = 20_000L
        /** Lateness beyond this is an outage, not jitter worth buffering for. */
        const val OUTAGE_US = 150_000L
        /** After a start, restart or outage, lateness is not taken as jitter for this long (bursts settle). */
        const val SETTLE_US = 500_000L
        const val RESTART_SPACING_US = 1_000_000L
        const val MAX_PHONE_MARGIN_US = 30_000L
        /** The phone-side margin falls by one frame after this long without a track underrun. */
        const val PHONE_RELAX_US = 20_000_000L
        /** Smoothing of the measured delay against the track's bursty pulls: 1/4 per frame, about 40 ms. */
        const val SMOOTHING = 4
        const val DEAD_BAND_US = 15_000L
        const val FAST_US = 80_000L
        /** Frames between two corrections: 10 (one per 100 ms), or 3 when far too high. */
        const val SPACING = 10
        const val FAST_SPACING = 3
    }
}
