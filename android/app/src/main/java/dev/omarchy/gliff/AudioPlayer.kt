package dev.omarchy.gliff

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTimestamp
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Handler
import android.util.Log
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicReference

/**
 * Plays the session's desktop audio on one urgent-audio thread: it takes the Opus packets the core
 * holds, asks a [Playout] what the next 10 ms frame is (scheduled by media time, see there), decodes
 * it with MediaCodec (audio/opus) and writes it to an AudioTrack (USAGE_GAME, so the phone's media
 * volume controls it) in 2.5 ms pieces, polling the core between pieces. The track is sized for what
 * the route granted (see [newTrack]: 10 ms for a fast track, at least 40 ms and the route's minimum
 * for a mixed one such as Bluetooth) and rebuilt when the route changes. Something is always written,
 * silence when nothing is due, so the track never runs dry by itself, its timestamp stays continuous,
 * and every frame's presentation time is known; that is what the playout delay is measured against.
 * Decoders are created before the track starts, and a spare is prepared off this thread, so a reset
 * never builds one on the playback path.
 *
 * Latency budget, from a packet's on-time arrival to the loudspeaker (the playout target): the time
 * from deciding a frame to hearing it (track buffer plus the output path: about 35 ms on a Galaxy Z
 * Fold's speaker, far more over Bluetooth), plus the lateness that recurs (ordinary jitter, and Wi-Fi
 * stalls that keep coming back; at most 160 ms of it), plus 10 ms. A one-off stall is concealed.
 *
 * Audio focus is requested on [start] and abandoned on [stop]. A transient loss (a call, a navigation
 * prompt) stops writing, so the short track buffer runs out into silence, and arriving audio is
 * discarded until focus returns. A permanent loss (another app starts playing) or a playback error
 * stops the player and reports [ended] on the main thread. Ducking is left to the platform. [start]
 * and [stop] are called on the main thread only.
 */
class AudioPlayer(private val context: Context, private val ui: Handler,
    private val poll: (Long) -> ByteArray? = { NativeCore.pollAudio(it) },
    /** The player stopped by itself: true for a permanent audio focus loss, false for a playback error. */
    private val ended: (Boolean) -> Unit) {
    private val manager = context.getSystemService(AudioManager::class.java)
    private val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_GAME)
        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build()
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN).setAudioAttributes(attributes)
        .setOnAudioFocusChangeListener({ change -> focusChanged(change) },ui).build()
    /** Each start gets a new generation; the thread runs only while its generation is current. */
    @Volatile private var generation = 0
    /** False while focus is lost transiently: nothing is played and arriving audio is discarded. */
    @Volatile private var audible = true
    @Volatile private var track: AudioTrack? = null
    private var handle = 0L
    private var focused = false
    /** What the last run learned about the link (the lateness it covered) and when, so a restart (resume,
     * a toggle, a focus change) does not relearn it through dropouts. Written by the playback thread. */
    @Volatile private var learned = Pair(0L,Long.MIN_VALUE)
    val playing get() = handle != 0L

    /**
     * Requests audio focus, then starts playing [session]. Idempotent for the same session. False when
     * focus is refused: then nothing was started, so the caller must not ask the core for audio.
     */
    fun start(session: Long): Boolean {
        if (session == 0L) return false
        if (session == handle) return true
        stop()
        if (manager?.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) return false
        focused = true; audible = true; handle = session
        val mine = ++generation
        Thread({ run(session,mine) },"sigil-audio").start()
        return true
    }
    /**
     * Silences at once; the playback thread releases the decoders and track as it exits. [reason] is
     * logged when this ends playback, so an audio stop is never a guess.
     */
    fun stop(reason: String = "replaced by a new start") {
        if (handle != 0L) Log.i(TAG,"stop: $reason")
        handle = 0L; generation++
        try { track?.pause() } catch (_: IllegalStateException) { }
        if (focused) { manager?.abandonAudioFocusRequest(focus); focused = false }
    }

    private fun focusChanged(change: Int) {
        when (change) {
            AudioManager.AUDIOFOCUS_GAIN -> { if (!audible) Log.i(TAG,"audio focus back: playing again"); audible = true }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> { Log.i(TAG,"audio focus lost for a while (a call or prompt): silent until it returns"); audible = false }
            AudioManager.AUDIOFOCUS_LOSS -> if (handle != 0L) { stop("audio focus lost permanently (another app plays)"); ended(true) }
            // AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK: the platform lowers our volume itself.
        }
    }

    private fun now() = System.nanoTime()/1000

    private fun run(session: Long, mine: Int) {
        runCatching { android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_AUDIO) }
            .onFailure { runCatching { android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO) } }
        val trace = AudioTrace.open(context)
        val playout = learned.let { (cover, at) ->
            if (cover > 0 && now()-at < LEARNED_US) Playout(initialCoverUs = cover) else Playout()
        }
        var codec: MediaCodec? = null
        val spare = AtomicReference<MediaCodec?>(null)
        var output: AudioTrack? = null
        val info = MediaCodec.BufferInfo()
        var pts = 0L
        /** The last frame played, unfaded: what a concealment fades out. */
        var previous: ShortArray? = null
        /** Audio was discarded while focus was away: the next packet starts a fresh decoder. */
        var resume = false
        val decodeErrors = ArrayDeque<Long>()
        var failure: String? = null
        var trackUnderruns = 0L
        val stamp = AudioTimestamp()
        /** Frames written to the track so far: the position the next frame starts at. */
        var written = 0L
        fun prepareSpare() {
            if (spare.get() != null) return
            Thread({
                runCatching { newDecoder() }.getOrNull()?.let { if (generation != mine || !spare.compareAndSet(null,it)) release(it) }
            },"sigil-audio-codec").start()
        }
        fun decodeOrNull(packet: AudioPacket): ShortArray? {
            val decoder = codec ?: return null
            return try {
                val t0 = now()
                decode(decoder,packet,pts,info).also { pts += OpusStream.FRAME_US; trace?.decodes?.add(t0,now()-t0,it.size.toLong()) }
            } catch (e: Exception) {
                if (e !is MediaCodec.CodecException && e !is IllegalStateException) throw e
                // A packet the decoder rejects (garbage from the host, or a codec fault): start a
                // fresh decoder and carry on, unless it keeps happening.
                val at = now(); decodeErrors.addLast(at)
                while (decodeErrors.first() < at-DECODE_ERROR_WINDOW_US) decodeErrors.removeFirst()
                if (decodeErrors.size >= DECODE_ERRORS) throw IllegalStateException("decoder keeps failing",e)
                release(decoder); codec = null
                null
            }
        }
        /** When the frame starting at track position [position] will be heard (µs, System.nanoTime clock). */
        fun presentUs(sink: AudioTrack, position: Long, now: Long): Long =
            if (sink.getTimestamp(stamp) && stamp.nanoTime > 0) stamp.nanoTime/1000+(position-stamp.framePosition)*1_000_000L/OpusStream.RATE
            else now+(position-(sink.playbackHeadPosition.toLong() and 0xffffffffL))*1_000_000L/OpusStream.RATE
        /** The next frame to write, as the playout decides. */
        fun produce(sink: AudioTrack): ShortArray {
            val now = now()
            val step = playout.next(presentUs(sink,written,now),now)
            when (step) {
                Playout.Step.Silence -> { trace?.frames?.add(-1,written,0,now); previous = null; return ShortArray(OpusStream.FRAME_SAMPLES) }
                is Playout.Step.Conceal -> {
                    trace?.decisions?.add(now,7,-1,playout.delayUs,playout.target(now),playout.size.toLong(),playout.pipelineUs)
                    trace?.frames?.add(-1,written,7,now)
                    // The last frame backwards, fading out: it continues the audio without a step.
                    val tail = previous?.takeIf { step.fadeOut }?.let { Pcm.reversed(it) }?.also { Pcm.fadeOut(it) }
                    previous = null
                    return tail ?: ShortArray(OpusStream.FRAME_SAMPLES)
                }
                is Playout.Step.Play -> {
                    trace?.decisions?.add(now,if (step.skipped != null) 2 else 1,step.packet.sequence,playout.delayUs,playout.target(now),
                        playout.size.toLong(),step.adjust.toLong())
                    trace?.frames?.add(step.packet.sequence,written,if (step.skipped != null) 2 else 1,now)
                    if (step.reset || resume || codec == null) {
                        codec?.let { release(it) }
                        codec = spare.getAndSet(null) ?: newDecoder()
                        resume = false; prepareSpare()
                    }
                    // Pre-roll: a decoder starting mid-stream is warmed on the packets just before.
                    for (warm in step.preroll) decodeOrNull(warm)
                    val skipped = step.skipped?.let { decodeOrNull(it) }
                    val pcm = decodeOrNull(step.packet)
                    if (pcm == null || pcm.isEmpty()) { previous = null; return ShortArray(OpusStream.FRAME_SAMPLES) }
                    val frame = OpusStream.FRAME_SAMPLES
                    // A skip: the skipped frame crossfades into this one, 10 ms less delay without a cut.
                    var out = if (skipped != null && skipped.size >= frame && pcm.size >= frame) Pcm.crossfade(skipped.copyOfRange(0,frame),pcm) else pcm
                    if (step.adjust != 0) out = Pcm.resample(out,out.size/OpusStream.CHANNELS+step.adjust)
                    previous = out.copyOfRange(maxOf(0,out.size-frame),out.size)
                    if (step.fadeIn) Pcm.fadeIn(out,minOf(out.size,frame))
                    return out
                }
            }
        }
        try {
            // Decoders exist before the track starts, so none is ever built on the playback path.
            codec = newDecoder(); spare.set(newDecoder())
            /** Set by the platform when the output route changes (Bluetooth connects, a headset is unplugged). */
            val rerouted = java.util.concurrent.atomic.AtomicBoolean(false)
            fun open(): AudioTrack {
                val made = newTrack(trace)
                runCatching { made.addOnRoutingChangedListener(android.media.AudioRouting.OnRoutingChangedListener { rerouted.set(true) },ui) }
                return made
            }
            var sink = open()
            output = sink; track = sink
            if (generation != mine) return
            sink.play()
            /** The device the track plays to (-1 until the platform says), so a change of route is noticed. */
            var device = -1
            var limit = growthLimit(sink)
            var counted = sink.underrunCount
            var frames = 0L
            var frame = ShortArray(0); var at = 0
            var batch = 0L
            var summaryAt = now()+SUMMARY_US
            var marks = LongArray(3)
            while (generation == mine) {
                val now = now()
                // Take everything the core holds; the playout decides what is too late.
                var polled = 0
                while (polled < 64) {
                    val bytes = poll(session) ?: break
                    polled++
                    val packet = AudioPacket.parse(bytes) ?: continue
                    trace?.arrivals?.add(now,packet.sequence,packet.flags.toLong(),packet.opusSize.toLong(),batch)
                    if (audible) playout.offer(packet,now)
                }
                if (polled > 0) batch++
                if (!audible) {
                    playout.clear(); previous = null; resume = true; frame = ShortArray(0); at = 0
                    // The track runs dry on purpose meanwhile: not an underrun to react to.
                    counted = sink.underrunCount
                    Thread.sleep(5); continue
                }
                if (trace != null && now >= summaryAt) {
                    // The playout's figures are taken here; the table work (sorting thousands of rows)
                    // runs on another thread: done here it starved a 10 ms track (seen in traces).
                    summaryAt = now+SUMMARY_US
                    val state = "q=${playout.size} target=${playout.target(now)/1000} delay=${playout.delayUs/1000} pipeline=${playout.pipelineUs/1000}" +
                        " concealed=${playout.concealed} late=${playout.late} adjustments=${playout.adjustments} skips=${playout.skips}" +
                        " trackUnderruns=$trackUnderruns buf=${sink.bufferSizeInFrames}"
                    val from = marks; val to = longArrayOf(trace.arrivals.rows.toLong(),trace.decisions.rows.toLong(),trace.writes.rows.toLong())
                    marks = to
                    Thread({ summary(trace,from,to,state) },"sigil-audio-trace").start()
                }
                if (at >= frame.size) {
                    // Between frames: a changed route needs a track made (and sized) for it. Its
                    // performance mode and buffer may differ completely (Bluetooth is never a fast track).
                    if (rerouted.getAndSet(false) || frames++ % ROUTE_CHECK_FRAMES == 0L) {
                        val now2 = runCatching { sink.routedDevice?.id }.getOrNull() ?: -1
                        if (device == -1) { device = now2; if (now2 != -1) note(trace,"route: ${describe(sink)}") }
                        else if (now2 != -1 && now2 != device) {
                            note(trace,"route changed from device $device: rebuilding the track")
                            runCatching { sink.pause(); sink.flush() }; sink.release()
                            sink = open(); output = sink; track = sink
                            if (generation != mine) break
                            sink.play()
                            device = -1; written = 0; counted = sink.underrunCount; limit = growthLimit(sink)
                            playout.restartOutput(); previous = null
                        }
                    }
                    frame = produce(sink); at = 0
                }
                val t0 = if (trace != null) now() else 0L
                val wrote = sink.write(frame,at,minOf(CHUNK_SAMPLES,frame.size-at),AudioTrack.WRITE_BLOCKING)
                if (wrote < 0) throw IllegalStateException("AudioTrack write failed ($wrote)")
                if (wrote == 0) { if (generation != mine) break; Thread.sleep(2); continue } // paused by stop()
                trace?.let { t ->
                    t.pcm(frame,at,wrote)
                    val ok = sink.getTimestamp(stamp)
                    t.writes.add(t0,now()-t0,(wrote/OpusStream.CHANNELS).toLong(),written+wrote/OpusStream.CHANNELS,sink.playbackHeadPosition.toLong() and 0xffffffffL,
                        sink.underrunCount.toLong(),if (ok) stamp.framePosition else -1,if (ok) stamp.nanoTime else -1)
                }
                at += wrote; written += wrote/OpusStream.CHANNELS
                val underrunsNow = sink.underrunCount
                if (underrunsNow > counted) {
                    // The track ran dry although something is always written: the phone was late, not
                    // the network. A larger buffer (a fast track by one burst, a mixed one by half, so a
                    // route that needs much more gets it within a few underruns); the playout measures
                    // the longer pipeline itself.
                    trackUnderruns += underrunsNow-counted; counted = underrunsNow
                    val size = sink.bufferSizeInFrames
                    val grown = if (sink.performanceMode == AudioTrack.PERFORMANCE_MODE_LOW_LATENCY) size+GROW_FRAMES else size+size/2
                    if (size < limit) {
                        runCatching { sink.setBufferSizeInFrames(minOf(limit,grown)) }
                        note(trace,"track underrun: buffer $size -> ${sink.bufferSizeInFrames} frames")
                    }
                }
            }
        } catch (_: InterruptedException) {
        } catch (e: Exception) {
            failure = e.javaClass.simpleName+(e.message?.let { ": $it" } ?: "")
        } finally {
            output?.let { runCatching { it.pause() } }
            val now = now()
            if (playout.started) learned = Pair(playout.coverUs,now)
            Log.i(TAG,"stopped: played=${playout.played} underruns=${playout.concealments} concealed=${playout.concealed} late=${playout.late}" +
                " dropped=${playout.dropped} skips=${playout.skips} adjustments=${playout.adjustments} holds=${playout.holds} starts=${playout.starts}" +
                " reanchors=${playout.reanchors} trackUnderruns=$trackUnderruns target=${playout.target(now)/1000}ms delay=${playout.delayUs/1000}ms" +
                " pipeline=${playout.pipelineUs/1000}ms ${output?.let { describe(it) }}" +
                (failure?.let { " failure=$it" } ?: ""))
            trace?.dump()
            codec?.let { release(it) }
            spare.getAndSet(null)?.let { release(it) }
            output?.let { runCatching { it.flush() }; it.release() }
            if (track === output) track = null
            if (failure != null) ui.post { if (generation == mine) { stop("playback failed: $failure"); ended(false) } }
        }
    }

    /** Debug trace only: one logcat line about the last [AudioTrace] interval; returns the new row marks. */
    private fun summary(t: AudioTrace, last: LongArray, now: LongArray, state: String) {
        val a = now[0].toInt(); val d = now[1].toInt(); val w = now[2].toInt()
        t.note("sum: arrivals=${a-last[0]} batches=${t.arrivalBatches(last[0].toInt(),a)} decisions=${t.decisionKinds(last[1].toInt(),d)}" +
            " maxWriteUs=${t.maxCol(t.writes,last[2].toInt(),w,1)} $state late=${t.lateness(last[0].toInt(),a)}")
    }

    /**
     * A track for the current route, sized for what the platform granted. It is built with room to grow
     * ([CAPACITY_MS], or more if the route's minimum is larger). Only a granted low-latency (fast) track
     * is then used small, [TRACK_MS]: getMinBufferSize can be far more than a fast track needs (120 ms on
     * a Galaxy Z Fold's speaker, where 10 ms plays cleanly). A mixed track (performance mode none, as
     * over Bluetooth) keeps at least the route's minimum and [MIXED_TRACK_MS]: smaller, it starves on
     * every mixer period, which sounds like total distortion.
     */
    private fun newTrack(trace: AudioTrace?): AudioTrack {
        val minimum = AudioTrack.getMinBufferSize(OpusStream.RATE,AudioFormat.CHANNEL_OUT_STEREO,AudioFormat.ENCODING_PCM_16BIT)
        val bytesPerFrame = OpusStream.CHANNELS*2
        val track = AudioTrack.Builder().setAudioAttributes(attributes)
            .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT).setSampleRate(OpusStream.RATE)
                .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO).build())
            .setTransferMode(AudioTrack.MODE_STREAM).setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
            .setBufferSizeInBytes(maxOf(2*minimum,CAPACITY_MS*OpusStream.RATE/1000*bytesPerFrame)).build()
        val fast = track.performanceMode == AudioTrack.PERFORMANCE_MODE_LOW_LATENCY
        val want = trace?.config?.get("track")?.toIntOrNull()
            ?: if (fast) TRACK_MS*OpusStream.RATE/1000 else maxOf(minimum/bytesPerFrame,MIXED_TRACK_MS*OpusStream.RATE/1000)
        runCatching { track.setBufferSizeInFrames(minOf(want,track.bufferCapacityInFrames)) }
        note(trace,"track: performanceMode=${mode(track.performanceMode)} buffer=${track.bufferSizeInFrames}/${track.bufferCapacityInFrames} frames" +
            " framesPerBuffer=${manager?.getProperty(AudioManager.PROPERTY_OUTPUT_FRAMES_PER_BUFFER)} minBuffer=$minimum bytes" +
            (trace?.let { " trace=${it.config}" } ?: ""))
        return track
    }
    /** Logcat, and the trace's notes when tracing. */
    private fun note(trace: AudioTrace?, line: String) { if (trace != null) trace.note(line) else Log.i(TAG,line) }
    /** How far real underruns may grow the buffer: a fast track a little, a mixed one up to its capacity. */
    private fun growthLimit(track: AudioTrack) =
        if (track.performanceMode == AudioTrack.PERFORMANCE_MODE_LOW_LATENCY) minOf(track.bufferCapacityInFrames,MAX_TRACK_MS*OpusStream.RATE/1000)
        else track.bufferCapacityInFrames
    private fun describe(track: AudioTrack): String {
        val device = runCatching { track.routedDevice }.getOrNull()
        return "device=${device?.let { "${it.type}/${it.productName}" }} performanceMode=${mode(track.performanceMode)}" +
            " buffer=${track.bufferSizeInFrames}/${track.bufferCapacityInFrames}"
    }
    private fun newDecoder(): MediaCodec {
        val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS,OpusStream.RATE,OpusStream.CHANNELS)
        format.setByteBuffer("csd-0",ByteBuffer.wrap(OpusStream.head()))
        format.setByteBuffer("csd-1",ByteBuffer.wrap(OpusStream.nanos(0)))
        format.setByteBuffer("csd-2",ByteBuffer.wrap(OpusStream.nanos(OpusStream.SEEK_PREROLL_NS)))
        val codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
        try { codec.configure(format,null,null,0); codec.start() } catch (e: Exception) { codec.release(); throw e }
        return codec
    }
    /** Queues one packet and collects whatever PCM the decoder has ready (possibly none yet). */
    private fun decode(codec: MediaCodec, packet: AudioPacket, pts: Long, info: MediaCodec.BufferInfo): ShortArray {
        val input = codec.dequeueInputBuffer(10_000)
        if (input < 0) return ShortArray(0)
        codec.getInputBuffer(input)!!.apply { clear(); put(packet.bytes,packet.opusOffset,packet.opusSize) }
        codec.queueInputBuffer(input,0,packet.opusSize,pts,0)
        var out = ShortArray(0)
        var wait = 5_000L
        while (true) {
            val index = codec.dequeueOutputBuffer(info,wait)
            when {
                index >= 0 -> {
                    val buffer = codec.getOutputBuffer(index)
                    if (buffer != null && info.size > 0) {
                        buffer.position(info.offset); buffer.limit(info.offset+info.size)
                        val samples = buffer.order(ByteOrder.nativeOrder()).asShortBuffer()
                        val at = out.size
                        out = out.copyOf(at+samples.remaining()); samples.get(out,at,samples.remaining())
                    }
                    codec.releaseOutputBuffer(index,false)
                    wait = 0
                }
                index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    val format = codec.outputFormat
                    check(format.getInteger(MediaFormat.KEY_CHANNEL_COUNT) == OpusStream.CHANNELS &&
                        format.getInteger(MediaFormat.KEY_SAMPLE_RATE) == OpusStream.RATE) { "unexpected decoder output" }
                    if (format.containsKey(MediaFormat.KEY_PCM_ENCODING))
                        check(format.getInteger(MediaFormat.KEY_PCM_ENCODING) == AudioFormat.ENCODING_PCM_16BIT) { "unexpected decoder output" }
                }
                else -> return out
            }
        }
    }
    private fun release(codec: MediaCodec) { runCatching { codec.stop() }; runCatching { codec.release() } }
    private fun mode(value: Int) = when (value) {
        AudioTrack.PERFORMANCE_MODE_LOW_LATENCY -> "low-latency"
        AudioTrack.PERFORMANCE_MODE_POWER_SAVING -> "power-saving"
        else -> "none"
    }
    companion object {
        const val TAG = "SigilAudio"
        const val SUMMARY_US = 5_000_000L
        /** A run's learned cover seeds the next one within this long. */
        const val LEARNED_US = 600_000_000L
        /** Buffer of a granted low-latency track; real underruns may grow it up to [MAX_TRACK_MS]. */
        const val TRACK_MS = 10
        const val MAX_TRACK_MS = 50
        /** A mixed (not low-latency) track, as over Bluetooth, uses at least this, or the route's minimum. */
        const val MIXED_TRACK_MS = 40
        /** Room the track is built with, so underruns can grow it. */
        const val CAPACITY_MS = 120
        /** The route is also checked this often (frames), in case a change is not reported. */
        const val ROUTE_CHECK_FRAMES = 50L
        /** Fast-track growth per real underrun: 3 ms (a mixed track grows by half instead). */
        const val GROW_FRAMES = 144
        /** Written per blocking call: 2.5 ms, so the core is polled about every 2.5 ms. */
        const val CHUNK_SAMPLES = OpusStream.FRAME_SAMPLES/4
        /** This many decoder errors within the window stop playback; fewer only reset the decoder. */
        const val DECODE_ERRORS = 3
        const val DECODE_ERROR_WINDOW_US = 10_000_000L
    }
}
