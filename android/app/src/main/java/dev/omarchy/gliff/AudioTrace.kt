package dev.omarchy.gliff

import android.content.Context
import android.content.pm.ApplicationInfo
import android.util.Log
import java.io.File

/**
 * Debug-only desktop audio measurements. Off unless the app is debuggable AND the app-private file
 * `files/audio-trace.conf` exists (written with `adb shell run-as dev.omarchy.gliff`), so release
 * builds and ordinary debug use pay nothing but a null check. When on, every stage is recorded into
 * preallocated tables (single writer each) and dumped as CSV, with the PCM handed to the AudioTrack,
 * to `files/audiotrace/<start>/` when playback stops; a compact summary goes to logcat every 5 s.
 *
 * Config (`key=value` lines): `pcm=<seconds>` PCM to keep (default 30), `track=<frames>` requested
 * AudioTrack buffer size, `poll=<ms>` poller period (default 1).
 */
class AudioTrace private constructor(private val dir: File, val config: Map<String,String>) {
    /** A fixed-capacity table of long columns, filled by one thread. */
    class Table(val name: String, val columns: List<String>, private val capacity: Int) {
        private val data = LongArray(capacity*columns.size)
        @Volatile var rows = 0; private set
        fun add(a: Long, b: Long = 0, c: Long = 0, d: Long = 0, e: Long = 0, f: Long = 0, g: Long = 0, h: Long = 0) {
            val r = rows; if (r >= capacity) return
            val o = r*columns.size; val n = columns.size
            data[o] = a; if (n > 1) data[o+1] = b; if (n > 2) data[o+2] = c; if (n > 3) data[o+3] = d
            if (n > 4) data[o+4] = e; if (n > 5) data[o+5] = f; if (n > 6) data[o+6] = g; if (n > 7) data[o+7] = h
            rows = r+1
        }
        operator fun get(row: Int, column: Int) = data[row*columns.size+column]
        fun write(dir: File) {
            File(dir,"$name.csv").bufferedWriter().use { w ->
                w.write(columns.joinToString(",")); w.newLine()
                val n = columns.size
                for (r in 0 until rows) {
                    for (c in 0 until n) { if (c > 0) w.write(','.code); w.write(data[r*n+c].toString()) }
                    w.newLine()
                }
            }
        }
    }
    /** Packets as the poller took them from the core: arrival time (µs), sequence, flags, Opus size, poll batch. */
    val arrivals = Table("arrivals",listOf("t","seq","flags","size","batch"),40_000)
    /** Jitter buffer decisions: time, kind, packet sequence, delay, target, queued packets, extra. */
    val decisions = Table("decisions",listOf("t","kind","seq","delay","target","queued","extra"),60_000)
    /** Decoder calls: start, duration (µs), samples out. */
    val decodes = Table("decodes",listOf("t","us","samples"),60_000)
    /** AudioTrack writes: start, duration (µs), frames, frames written so far, head position, underruns, timestamp frame, timestamp ns. */
    val writes = Table("writes",listOf("t","us","frames","written","head","underruns","tsFrame","tsNs"),150_000)
    /** Where each 10 ms frame starts in the track: sequence (-1 for fills), track frame position, kind, time handed over. */
    val frames = Table("frames",listOf("seq","position","kind","t"),40_000)
    private val pcm = ShortArray((config["pcm"]?.toIntOrNull() ?: 30).coerceIn(0,120)*OpusStream.RATE*OpusStream.CHANNELS)
    private var pcmAt = 0
    val notes = StringBuilder()

    fun pcm(samples: ShortArray, offset: Int, count: Int) {
        val n = minOf(count,pcm.size-pcmAt); if (n <= 0) return
        System.arraycopy(samples,offset,pcm,pcmAt,n); pcmAt += n
    }
    /** Poll batches in rows [from, to): count, most packets in one, longest pause between two (ms). */
    fun arrivalBatches(from: Int, to: Int): String {
        if (to <= from) return "0"
        var batches = 0; var most = 0; var run = 0; var gap = 0L; var prevBatch = -1L; var prevT = -1L
        for (r in from until to) {
            val b = arrivals[r,4]; val t = arrivals[r,0]
            if (b != prevBatch) { batches++; run = 0; if (prevT >= 0) gap = maxOf(gap,t-prevT); prevBatch = b; prevT = t }
            run++; most = maxOf(most,run)
        }
        return "$batches/maxPkts=$most/maxPauseMs=${gap/1000}"
    }
    /** Arrival lateness within rows [from, to) against the earliest offset in them: p50/p90/p99/max ms. */
    fun lateness(from: Int, to: Int): String {
        if (to-from < 2) return "-"
        val offsets = LongArray(to-from) { arrivals[from+it,0]-arrivals[from+it,1]*10_000L }
        val min = offsets.min(); for (i in offsets.indices) offsets[i] -= min
        offsets.sort()
        fun q(p: Double) = offsets[minOf(offsets.size-1,(p*offsets.size).toInt())]/1000
        return "${q(.5)}/${q(.9)}/${q(.99)}/${offsets.last()/1000}"
    }
    fun decisionKinds(from: Int, to: Int): String {
        val counts = IntArray(8); var adjusted = 0
        for (r in from until to) { val k = decisions[r,1].toInt().coerceIn(0,7); counts[k]++; if (k == 1 && decisions[r,6] != 0L) adjusted++ }
        return "play=${counts[1]} adjusted=$adjusted skip=${counts[2]} conceal=${counts[7]}"
    }
    fun maxCol(table: Table, from: Int, to: Int, column: Int): Long { var m = 0L; for (r in from until to) m = maxOf(m,table[r,column]); return m }
    fun note(line: String) { synchronized(notes) { notes.append(line).append('\n') }; Log.i(AudioPlayer.TAG,line) }

    fun dump() {
        runCatching {
            dir.mkdirs()
            for (t in listOf(arrivals,decisions,decodes,writes,frames)) t.write(dir)
            File(dir,"notes.txt").writeText(synchronized(notes) { notes.toString() })
            File(dir,"config.txt").writeText(config.entries.joinToString("\n") { "${it.key}=${it.value}" })
            File(dir,"pcm.raw").outputStream().buffered().use { out ->
                val bytes = ByteArray(pcmAt*2)
                for (i in 0 until pcmAt) { val s = pcm[i].toInt(); bytes[2*i] = s.toByte(); bytes[2*i+1] = (s shr 8).toByte() }
                out.write(bytes)
            }
            Log.i(AudioPlayer.TAG,"trace dumped to $dir")
        }.onFailure { Log.w(AudioPlayer.TAG,"trace dump failed",it) }
    }

    companion object {
        fun open(context: Context): AudioTrace? {
            if (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0) return null
            val file = File(context.filesDir,"audio-trace.conf")
            if (!file.exists()) return null
            val config = runCatching { file.readLines() }.getOrDefault(emptyList())
                .mapNotNull { line -> line.split('=',limit = 2).takeIf { it.size == 2 }?.let { it[0].trim() to it[1].trim() } }.toMap()
            val stamp = java.text.SimpleDateFormat("HHmmss",java.util.Locale.US).format(java.util.Date())
            return AudioTrace(File(context.filesDir,"audiotrace/$stamp"),config)
        }
    }
}
