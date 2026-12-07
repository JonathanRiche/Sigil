package dev.omarchy.gliff

/**
 * Desktop audio pieces that need no Android classes, so they are unit-tested: the native packet
 * format, event 16, the Opus decoder configuration and the playout buffer. See INTERFACE.md.
 */

/** One packet from NativeCore.pollAudio: `[sequence u32 LE][flags u8][one Opus packet]`. */
class AudioPacket(val sequence: Long, val flags: Int, val bytes: ByteArray) {
    /** Packets before this one are missing (a sequence gap, or dropped because playback fell behind). */
    val discontinuity get() = flags and DISCONTINUITY != 0
    /** First packet of a new encoder stream: reset the decoder and the playout timeline first. */
    val restart get() = flags and RESTART != 0
    val opusOffset get() = HEADER
    val opusSize get() = bytes.size - HEADER
    companion object {
        const val HEADER = 5
        const val MAX_OPUS = 1275
        const val DISCONTINUITY = 1
        const val RESTART = 2
        /** Null for anything that is not exactly one valid packet. */
        fun parse(bytes: ByteArray?): AudioPacket? {
            if (bytes == null || bytes.size !in HEADER+1..HEADER+MAX_OPUS) return null
            val flags = bytes[4].toInt() and 0xff
            if (flags and (DISCONTINUITY or RESTART).inv() != 0) return null
            val sequence = (bytes[0].toLong() and 0xff) or ((bytes[1].toLong() and 0xff) shl 8) or
                ((bytes[2].toLong() and 0xff) shl 16) or ((bytes[3].toLong() and 0xff) shl 24)
            return AudioPacket(sequence,flags,bytes)
        }
    }
}

/** Event 16: `[16][state u8][run u32 LE][UTF-8 fixed message]`. The message is fixed client text from the core. */
object AudioStatus {
    const val EVENT = 16
    const val STOPPED = 0
    const val STARTING = 1
    const val STREAMING = 2
    /** The desktop lacks something audio needs. */
    const val UNAVAILABLE = 3
    /** Audio stopped by itself; turning it on again may help. */
    const val FAILED = 4
    /** [run] is the number NativeCore.setAudio(handle,true) returned for the start this status belongs to. */
    data class Status(val state: Int, val run: Long, val text: String)
    /** Null for a malformed event. */
    fun parse(event: ByteArray): Status? {
        if (event.size < 6 || (event[0].toInt() and 0xff) != EVENT) return null
        val state = event[1].toInt() and 0xff
        if (state > FAILED) return null
        val run = (event[2].toLong() and 0xff) or ((event[3].toLong() and 0xff) shl 8) or
            ((event[4].toLong() and 0xff) shl 16) or ((event[5].toLong() and 0xff) shl 24)
        val text = event.copyOfRange(6,event.size).toString(Charsets.UTF_8).filterNot { it.isISOControl() }.take(160)
        return Status(state,run,text)
    }
    /** "Desktop audio needs libopus on the desktop" becomes "Needs libopus on the desktop". */
    fun reason(message: String) = message.removePrefix("Desktop audio ").replaceFirstChar { it.uppercase() }
}

/** Decoder configuration for the host stream: 48 kHz stereo Opus, one 10 ms frame per packet. */
object OpusStream {
    const val RATE = 48000
    const val CHANNELS = 2
    const val FRAME = 480
    const val FRAME_US = 10_000L
    /** Interleaved 16-bit samples in one decoded frame. */
    const val FRAME_SAMPLES = FRAME*CHANNELS
    /** RFC 7845 identification header ("OpusHead"), csd-0 for MediaCodec. Channel mapping family 0. */
    fun head(preSkip: Int = 0): ByteArray {
        val out = ByteArray(19)
        "OpusHead".toByteArray(Charsets.US_ASCII).copyInto(out)
        out[8] = 1; out[9] = CHANNELS.toByte()
        out[10] = (preSkip and 0xff).toByte(); out[11] = (preSkip shr 8 and 0xff).toByte()
        for (i in 0 until 4) out[12+i] = (RATE shr (8*i) and 0xff).toByte()
        // Output gain 0, mapping family 0: already zero.
        return out
    }
    /** csd-1 (codec delay) and csd-2 (seek pre-roll) are little-endian 64-bit nanoseconds. */
    fun nanos(value: Long): ByteArray = ByteArray(8) { i -> (value shr (8*i) and 0xff).toByte() }
    const val SEEK_PREROLL_NS = 80_000_000L
}

/** Short ramps and crossfades so starts, gaps and latency corrections do not click. Interleaved stereo. */
object Pcm {
    /**
     * The frame played backwards (stereo frames reversed, channels kept): it starts exactly where the
     * frame ended, so a concealment that fades it out continues the audio without a step.
     */
    fun reversed(samples: ShortArray): ShortArray {
        val channels = OpusStream.CHANNELS; val frames = samples.size/channels
        return ShortArray(frames*channels) { i -> samples[(frames-1-i/channels)*channels+i%channels] }
    }
    fun fadeIn(samples: ShortArray, count: Int = samples.size) = ramp(samples,count,true)
    fun fadeOut(samples: ShortArray, count: Int = samples.size) = ramp(samples,count,false)
    private fun ramp(samples: ShortArray, count: Int, rising: Boolean) {
        val frames = count/OpusStream.CHANNELS
        if (frames <= 0) return
        for (frame in 0 until frames) {
            val gain = if (rising) frame.toFloat()/frames else (frames-1-frame).toFloat()/frames
            for (c in 0 until OpusStream.CHANNELS) {
                val i = frame*OpusStream.CHANNELS+c
                samples[i] = (samples[i]*gain).toInt().toShort()
            }
        }
    }
    /**
     * One frame that starts exactly like [from] and ends exactly like [to], crossfading over its whole
     * length (equal-power is not needed for 10 ms). Any samples of [to] beyond [from]'s length follow
     * unchanged. Used for both latency corrections, so neither side of the cut clicks:
     *  - skip 10 ms: `crossfade(skippedFrame, nextFrame)` replaces both frames; it starts as the natural
     *    continuation of what played before and ends as the frame that follows.
     *  - stretch 10 ms: `crossfade(nextFrame, previousFrame)` is played before nextFrame; it continues
     *    the previous frame naturally and ends like the previous frame, which nextFrame follows naturally.
     */
    /**
     * Linear-interpolation resampling of interleaved stereo to [frames] frames, keeping the first and
     * last frame exactly. Used to play a 10 ms frame one sample shorter or longer (0.2 %), which steers
     * the playout delay without an audible cut.
     */
    fun resample(samples: ShortArray, frames: Int): ShortArray {
        val channels = OpusStream.CHANNELS
        val inFrames = samples.size/channels
        if (inFrames < 2 || frames < 2 || frames == inFrames) return samples
        val out = ShortArray(frames*channels)
        val step = (inFrames-1).toDouble()/(frames-1)
        for (i in 0 until frames) {
            val at = i*step; val k = minOf(at.toInt(),inFrames-2); val f = at-k
            for (c in 0 until channels) {
                val a = samples[k*channels+c]; val b = samples[(k+1)*channels+c]
                out[i*channels+c] = Math.round(a+(b-a)*f).toInt().coerceIn(-32768,32767).toShort()
            }
        }
        return out
    }
    fun crossfade(from: ShortArray, to: ShortArray): ShortArray {
        val out = to.copyOf()
        val frames = minOf(from.size,to.size)/OpusStream.CHANNELS
        for (frame in 0 until frames) {
            val gain = (frame+0.5f)/frames
            for (c in 0 until OpusStream.CHANNELS) {
                val i = frame*OpusStream.CHANNELS+c
                out[i] = (from[i]*(1-gain)+to[i]*gain).toInt().coerceIn(-32768,32767).toShort()
            }
        }
        return out
    }
}

/**
 * Smallest (or largest) value seen within a sliding time window, in fixed buckets, so memory and
 * work stay constant. Times are microseconds of any monotonic clock.
 */
class WindowExtreme(private val windowUs: Long, private val buckets: Int, private val largest: Boolean) {
    private val span = windowUs/buckets
    private val index = LongArray(buckets) { Long.MIN_VALUE }
    private val value = LongArray(buckets)
    fun add(nowUs: Long, sample: Long) {
        val at = Math.floorDiv(nowUs,span); val slot = Math.floorMod(at,buckets.toLong()).toInt()
        if (index[slot] != at) { index[slot] = at; value[slot] = sample }
        else value[slot] = if (largest) maxOf(value[slot],sample) else minOf(value[slot],sample)
    }
    /** Null when nothing was added within the window. */
    fun get(nowUs: Long): Long? {
        val at = Math.floorDiv(nowUs,span)
        var best: Long? = null
        for (slot in 0 until buckets) {
            if (index[slot] == Long.MIN_VALUE || index[slot] <= at-buckets || index[slot] > at) continue
            val v = value[slot]
            best = if (best == null) v else if (largest) maxOf(best,v) else minOf(best,v)
        }
        return best
    }
    fun clear() { index.fill(Long.MIN_VALUE) }
}


/**
 * Highest values per fixed time slot (one second by default) over a sliding window, so the playout
 * target can ask "what lateness recurred at least k times in the last minute". Constant memory.
 */
class SlotMaxima(private val slots: Int = 60, private val slotUs: Long = 1_000_000L) {
    private val index = LongArray(slots) { Long.MIN_VALUE }
    private val value = LongArray(slots)
    fun add(nowUs: Long, sample: Long) {
        val at = Math.floorDiv(nowUs,slotUs); val slot = Math.floorMod(at,slots.toLong()).toInt()
        if (index[slot] != at) { index[slot] = at; value[slot] = sample } else value[slot] = maxOf(value[slot],sample)
    }
    /** The [rank]-th highest slot maximum (1 = highest) not above [limit] within the window, or null. */
    fun highest(nowUs: Long, rank: Int, limit: Long = Long.MAX_VALUE): Long? {
        val at = Math.floorDiv(nowUs,slotUs)
        val live = (0 until slots).filter { index[it] != Long.MIN_VALUE && index[it] > at-slots && index[it] <= at && value[it] <= limit }
            .map { value[it] }.sortedDescending()
        return live.getOrNull(rank-1)
    }
    /** Slots with a value within the window. */
    fun count(nowUs: Long): Int { val at = Math.floorDiv(nowUs,slotUs); return (0 until slots).count { index[it] != Long.MIN_VALUE && index[it] > at-slots && index[it] <= at } }
    fun clear() { index.fill(Long.MIN_VALUE) }
}

/**
 * Playout buffer for the 10 ms Opus packets, scheduled by media time rather than arrival time.
 * Clock-driven (microseconds, passed in) so it is unit-tested with simulated time; not thread-safe,
 * owned by the playback thread.
 *
 * Each sequence number is 10 ms of desktop time, so `arrival - position x 10 ms` is constant for
 * punctual packets; its minimum over [REF_WINDOW_US] is the on-time reference (it follows clock
 * drift), and a packet's excess over it is its lateness. The player asks for one frame at a time and
 * says when that frame will be heard (`presentUs`, from the AudioTrack's timestamp), so the playout
 * delay of frame N is `presentUs - (reference + N x 10 ms)`: everything added on the phone, from the
 * packet's on-time arrival to the loudspeaker, without any write or pull burst noise.
 *
 * Frame N is played at a fixed delay (the target). A frame that is not there when due is concealed
 * (the last frame fades out, then silence) and the timeline moves on, so a stall costs exactly the
 * part of it the delay did not cover and nothing afterwards: the late packets are discarded on
 * arrival, no catch-up is needed, and bursts never cause corrections. The delay is kept on target by
 * playing at most one frame in [ADJUST_EVERY] one sample shorter or longer (0.026 % speed, inaudible,
 * also beside the desktop's own speakers) while it is more than [ADJUST_START_US] off; only an error above [BIG_US] (a wrong start reference) skips a
 * whole crossfaded frame. Too little delay is never fixed by an inserted frame: the next missing
 * frame is held instead (its concealment simply lasts one frame longer).
 *
 * The target is `cover + pipeline + margin`: `pipeline` is the measured time from deciding a frame
 * to hearing it (track buffer and output path), `cover` the lateness that recurred in at least
 * [COVER_RANK] separate seconds of the last minute (so ordinary jitter, and stalls that keep coming
 * back, are absorbed, while a one-off stall is concealed instead of raising latency for a minute),
 * ignoring lateness above [maxCoverUs] (the output path's own latency, large over Bluetooth, always
 * comes on top). It rises at once (the delay follows by
 * holding frames that are being concealed anyway) and falls by at most [DESCENT_US_PER_S], which the
 * sample adjustments follow without a skip. A new run starts from the previous run's cover.
 */
class Playout(val minTargetUs: Long = 30_000L, val maxCoverUs: Long = 160_000L, private val capacity: Int = 64,
    /** Lateness assumed until a few seconds are measured: what the previous run learned, if recent. */
    private val initialCoverUs: Long = INITIAL_COVER_US) {
    sealed class Step {
        /** Nothing is due (not started, or idle): write silence. */
        object Silence : Step()
        /** The due frame is missing. [fadeOut]: audio was playing; fade the last frame out first. */
        class Conceal(val fadeOut: Boolean) : Step()
        /**
         * Decode and play [packet]. [reset]: start a fresh decoder first. [fadeIn]: it follows silence or
         * concealment. [skipped]: decode that packet first and crossfade it into [packet] as one frame (10 ms
         * less delay). [adjust]: play the frame this many samples longer (+1) or shorter (-1). [preroll]:
         * decode these first and discard the output (the packets just before a mid-stream start, so the
         * decoder does not start cold: a cold start pops).
         */
        class Play(val packet: AudioPacket, val reset: Boolean, val fadeIn: Boolean, val skipped: AudioPacket? = null, val adjust: Int = 0,
                   val preroll: List<AudioPacket> = emptyList()) : Step()
    }
    private class Entry(val packet: AudioPacket, val position: Long)
    private val queue = ArrayDeque<Entry>()
    /** Packets dropped as overdue right before a start, newest last: decoder pre-roll. */
    private val preroll = ArrayDeque<Entry>()
    private val floor = WindowExtreme(REF_WINDOW_US,20,false)
    private val history = SlotMaxima()
    private val pipe = WindowExtreme(PIPE_WINDOW_US,4,true)
    private var reference = Long.MIN_VALUE
    private var lastSequence = -1L
    private var lastPosition = -1L
    private var nextPosition = 0L
    private var settleUntil = Long.MIN_VALUE
    private var lastArrival = Long.MIN_VALUE
    private var lateSince = Long.MIN_VALUE
    private var lastRestart = Long.MIN_VALUE
    private var pendingReset = false
    private var audio = false
    private var adjusting = 0
    private var sinceAdjust = 0
    private var sinceBig = 0
    private var errorUs = 0L
    private var currentTarget = 0L
    private var targetAt = 0L
    var started = false; private set
    /** Delay of the last frame decided, µs (0 before the first). */
    var delayUs = 0L; private set
    var pipelineUs = 0L; private set
    /** The lateness the target covers now, µs: worth handing to the next run as its initial cover. */
    var coverUs = 0L; private set
    var played = 0L; private set
    /** Frames concealed, and the episodes they came in. */
    var concealed = 0L; private set
    var concealments = 0L; private set
    /** Packets that arrived after their frame had been concealed. */
    var late = 0L; private set
    /** Packets dropped otherwise: overdue at a start, a restart, capacity, out of order. */
    var dropped = 0L; private set
    var skips = 0L; private set
    var adjustments = 0L; private set
    var holds = 0L; private set
    var starts = 0L; private set
    var reanchors = 0L; private set
    val size get() = queue.size

    /** The playout delay aimed for now, µs. */
    fun target(nowUs: Long): Long {
        val pipeline = pipelineUs
        // Until a few seconds have been measured, assume ordinary Wi-Fi jitter.
        val floor = if (history.count(nowUs) < HISTORY_SECONDS) initialCoverUs else MIN_COVER_US
        val cover = minOf(maxCoverUs,maxOf(floor,history.highest(nowUs,COVER_RANK,maxCoverUs) ?: 0L))
        coverUs = cover
        val want = maxOf(minTargetUs,cover+pipeline+MARGIN_US)
        if (want >= currentTarget || currentTarget == 0L) currentTarget = want
        else currentTarget = maxOf(want,currentTarget-(nowUs-targetAt)*DESCENT_US_PER_S/1_000_000L)
        targetAt = nowUs
        return currentTarget
    }

    fun offer(packet: AudioPacket, arrivalUs: Long) {
        if (packet.restart) {
            // A new encoder stream: its sequence starts afresh. A host restarting faster than once a
            // second is not believed: the timeline restarts, the decoder is not recreated.
            val believed = lastRestart == Long.MIN_VALUE || arrivalUs-lastRestart >= RESTART_SPACING_US
            lastRestart = arrivalUs
            dropped += queue.size; queue.clear()
            if (believed) pendingReset = true
            lastSequence = -1L; floor.clear(); reference = Long.MIN_VALUE
            if (started) { started = false }
            settleUntil = arrivalUs+SETTLE_US
        }
        val position: Long
        if (lastSequence < 0) {
            position = 0L
            if (settleUntil == Long.MIN_VALUE || settleUntil < arrivalUs) settleUntil = arrivalUs+SETTLE_US
        } else {
            // Signed 32-bit distance, so the sequence may wrap; an earlier packet arriving after a later
            // one (never over the core's ordered ring, but cheap to allow) still finds its place.
            position = lastPosition+(packet.sequence-lastSequence).toInt()
        }
        if (position >= lastPosition || lastSequence < 0) { lastPosition = position; lastSequence = packet.sequence }
        lastArrival = arrivalUs
        val offset = arrivalUs-position*FRAME_US
        floor.add(arrivalUs,offset)
        reference = floor.get(arrivalUs) ?: offset
        if (arrivalUs >= settleUntil) history.add(arrivalUs,offset-reference)
        if (started && position < nextPosition) {
            late++
            if (lateSince == Long.MIN_VALUE) lateSince = arrivalUs
            else if (arrivalUs-lateSince > REANCHOR_US) {
                // Everything has been late for a while: the network delay itself grew beyond what the
                // reference allows. Follow it rather than conceal for the rest of the window.
                reanchors++; floor.clear(); floor.add(arrivalUs,offset); reference = offset
                started = false; lateSince = Long.MIN_VALUE
                insert(Entry(packet,position))
            }
            return
        }
        lateSince = Long.MIN_VALUE
        insert(Entry(packet,position))
    }
    /** Keeps the queue in position order; a duplicate is dropped. */
    private fun insert(entry: Entry) {
        var at = queue.size
        while (at > 0 && queue[at-1].position >= entry.position) at--
        if (at < queue.size && queue[at].position == entry.position) { dropped++; return }
        queue.add(at,entry)
        while (queue.size > capacity) { queue.removeFirst(); dropped++ }
    }

    private fun delay(position: Long, presentUs: Long) = presentUs-(reference+position*FRAME_US)

    /**
     * The step for the next 10 ms frame, which will be heard at [presentUs]; [nowUs] is the time of
     * deciding (so `presentUs - nowUs` is the pipeline after this point).
     */
    fun next(presentUs: Long, nowUs: Long): Step {
        pipe.add(nowUs,presentUs-nowUs)
        pipelineUs = maxOf(0L,pipe.get(nowUs) ?: (presentUs-nowUs))
        val target = target(nowUs)
        if (!started) {
            // Whatever played before (a replaced stream) fades out before anything starts.
            if (audio) return conceal()
            if (queue.isEmpty() || nowUs < settleUntil || reference == Long.MIN_VALUE) return silence()
            // Start once the oldest packet is due; packets already overdue are dropped so playback
            // starts at the target delay, not behind it.
            while (queue.size > 1 && delay(queue.first().position,presentUs) > target+FRAME_US/2) {
                val gone = queue.removeFirst(); dropped++
                // The newest few go to the decoder as pre-roll if they lead straight to the start.
                if (preroll.isNotEmpty() && preroll.last().position != gone.position-1) preroll.clear()
                preroll.addLast(gone); while (preroll.size > PREROLL) preroll.removeFirst()
            }
            if (delay(queue.first().position,presentUs) < target-FRAME_US/2) return silence()
            started = true; starts++; nextPosition = queue.first().position
            if (preroll.isNotEmpty() && preroll.last().position != nextPosition-1) preroll.clear()
            errorUs = delay(nextPosition,presentUs)-target; adjusting = 0; sinceBig = 0
        }
        if (queue.isEmpty() && nowUs-lastArrival > IDLE_US) {
            // Nothing has arrived for a while (the desktop or the link stopped): wait for audio again.
            started = false
            return if (audio) conceal() else silence()
        }
        while (queue.isNotEmpty() && queue.first().position < nextPosition) { queue.removeFirst(); late++ }
        val error = delay(nextPosition,presentUs)-target
        errorUs += (error-errorUs)/ERROR_SMOOTHING
        delayUs = error+target
        sinceBig++
        val entry = queue.firstOrNull()
        if (entry == null || entry.position != nextPosition) {
            // Missing when due. With too little delay, hold this frame (the delay grows by the
            // concealed frame); otherwise move on and the late packet is discarded when it comes.
            if (error < -HOLD_US) holds++ else nextPosition++
            return conceal()
        }
        queue.removeFirst(); nextPosition++
        if (error > BIG_US && sinceBig >= BIG_SPACING && queue.firstOrNull()?.position == nextPosition && !pendingReset) {
            val following = queue.removeFirst(); nextPosition++
            skips++; sinceBig = 0; errorUs -= FRAME_US
            return play(following,skipped = entry.packet)
        }
        // Sample-level steering with hysteresis: start beyond ADJUST_START_US, stop within ADJUST_STOP_US.
        // The direction always follows the error's sign, also when a hold carries it across at once.
        adjusting = when {
            errorUs > ADJUST_START_US -> -1
            errorUs < -ADJUST_START_US -> 1
            adjusting == -1 && errorUs > ADJUST_STOP_US -> -1
            adjusting == 1 && errorUs < -ADJUST_STOP_US -> 1
            else -> 0
        }
        // Sparse: at most one adjusted frame in ADJUST_EVERY (0.026 % speed, still 2.6 times the worst
        // clock drift), so the pitch never audibly moves, even heard beside the desktop's own speakers.
        sinceAdjust++
        val adjust = if (adjusting != 0 && sinceAdjust >= ADJUST_EVERY) { sinceAdjust = 0; adjustments++; adjusting } else 0
        return play(entry,adjust = adjust)
    }
    private fun play(entry: Entry, skipped: AudioPacket? = null, adjust: Int = 0): Step.Play {
        // A restart packet begins its stream: nothing before it belongs to the new decoder.
        val warm = if (entry.packet.restart) emptyList() else preroll.map { it.packet }
        val step = Step.Play(entry.packet,pendingReset,!audio || pendingReset,skipped,adjust,warm)
        preroll.clear()
        pendingReset = false; audio = true; played++
        return step
    }
    private fun conceal(): Step { val first = audio; if (first) concealments++; concealed++; audio = false; return Step.Conceal(first) }
    /** Silence; when audio was playing, its last frame fades out first so nothing is cut off. */
    private fun silence(): Step = if (audio) conceal() else Step.Silence
    /**
     * The output was replaced (a new route, so a new track): start again from what is queued, at the
     * target delay of the new output path, fading in.
     */
    fun restartOutput() { started = false; audio = false; pipe.clear() }
    /** Forget everything queued, for example while audio focus is lost. The next packets start afresh. */
    fun clear() { dropped += queue.size; queue.clear(); started = false; audio = false }

    companion object {
        const val FRAME_US = 10_000L
        /** On-time reference: the smallest arrival offset over this window. */
        const val REF_WINDOW_US = 20_000_000L
        /** The pipeline (deciding a frame to hearing it) is its largest value over this window. */
        const val PIPE_WINDOW_US = 2_000_000L
        /** Lateness that recurred in at least this many seconds of the last minute is covered. */
        const val COVER_RANK = 2
        const val MIN_COVER_US = 10_000L
        const val INITIAL_COVER_US = 30_000L
        const val HISTORY_SECONDS = 5
        const val MARGIN_US = 10_000L
        /** How fast the target may fall: within what the sparse one-sample adjustments correct (0.26 ms/s). */
        const val DESCENT_US_PER_S = 200L
        const val ADJUST_EVERY = 8
        /** Arrivals right after a (re)start are bursty and not counted as lateness; playback waits for them. */
        const val SETTLE_US = 300_000L
        const val RESTART_SPACING_US = 1_000_000L
        const val IDLE_US = 1_000_000L
        const val REANCHOR_US = 1_000_000L
        const val HOLD_US = 5_000L
        const val ADJUST_START_US = 3_000L
        const val ADJUST_STOP_US = 1_000L
        const val ERROR_SMOOTHING = 4
        const val BIG_US = 30_000L
        /** Packets decoded (output discarded) before a mid-stream start: CELT converges within a few frames. */
        const val PREROLL = 3
        /** Frames between two whole-frame skips. */
        const val BIG_SPACING = 25
    }
}
