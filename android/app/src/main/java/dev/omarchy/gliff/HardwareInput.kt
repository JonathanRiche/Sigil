package dev.omarchy.gliff

import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.hypot
import kotlin.math.roundToInt

/**
 * Packets for the host input-helper channel (NativeCore.sendInput). Little endian, shared with
 * the Rust core. Pure Kotlin so the byte layout is unit-tested without a device.
 */
object InputPackets {
    const val PAD_STATE = 0x01
    const val PAD_DISCONNECT = 0x02
    const val RELATIVE_MOUSE = 0x03
    const val RELEASE_ALL = 0x04
    const val PADS = 4

    /** `[0x01][pad][buttons u32][lx][ly][rx][ry] i16 [lt][rt] u8`, 16 bytes. Sticks use +Y down. */
    fun padState(pad: Int, buttons: Int, lx: Int, ly: Int, rx: Int, ry: Int, lt: Int, rt: Int): ByteArray {
        require(pad in 0 until PADS)
        return ByteBuffer.allocate(16).order(ByteOrder.LITTLE_ENDIAN).apply {
            put(PAD_STATE.toByte()); put(pad.toByte()); putInt(buttons and PadButtons.ALL)
            for (axis in intArrayOf(lx,ly,rx,ry)) putShort(axis.coerceIn(-32768,32767).toShort())
            put(lt.coerceIn(0,255).toByte()); put(rt.coerceIn(0,255).toByte())
        }.array()
    }
    fun padDisconnect(pad: Int): ByteArray { require(pad in 0 until PADS); return byteArrayOf(PAD_DISCONNECT.toByte(),pad.toByte()) }
    /** `[0x04]`: every host pad goes neutral (buttons up, sticks centred, triggers 0); devices stay. */
    fun releaseAll(): ByteArray = byteArrayOf(RELEASE_ALL.toByte())
    fun neutralPad(pad: Int) = padState(pad,0,0,0,0,0,0,0)
    /** `[0x03][dx i16][dy i16]`; callers split larger motion (see [RelativeAccumulator]). */
    fun relativeMouse(dx: Int, dy: Int): ByteArray = ByteBuffer.allocate(5).order(ByteOrder.LITTLE_ENDIAN).apply {
        put(RELATIVE_MOUSE.toByte()); putShort(dx.coerceIn(-32768,32767).toShort()); putShort(dy.coerceIn(-32768,32767).toShort())
    }.array()
}

/**
 * NativeCore.sendInput results (`SendStatus` in core/src/input.rs). Releases (neutral pad state,
 * disconnect, release-all) are never refused with [QUEUE_FULL].
 */
object InputStatus {
    /** Queued for the host helper. */
    const val QUEUED = 0
    /** Channel open but momentarily full: keep the latest state and resend it shortly. */
    const val QUEUE_FULL = 1
    /** No helper channel (never opened, helper exited, session closing). Reopen to send again. */
    const val NOT_OPEN = 2
    /** Malformed packet; a bug, never retried. */
    const val REJECTED = 3
}

/**
 * Per-pad delivery bookkeeping for [ControllerInput], pure so it is unit-tested. A state counts as
 * delivered only once the core queued it; the core coalesces and always writes the latest, so
 * deduplicating against the last queued state is exact. A state refused for queue space stays
 * "waiting" and the caller resends the pad's then-current state shortly.
 */
class PadOutbox(private val send: (ByteArray) -> Int) {
    private val sent = arrayOfNulls<ByteArray>(InputPackets.PADS)
    private val waiting = BooleanArray(InputPackets.PADS)
    /** Some pad's latest state was refused for queue space; publish it again shortly. */
    val retryNeeded get() = waiting.any { it }
    fun waiting(slot: Int) = waiting[slot]
    /** Sends [packet] unless the core already holds exactly it; [force] resends anyway (heartbeat). */
    fun publish(slot: Int, packet: ByteArray, force: Boolean = false): Int {
        if (!force && sent[slot]?.contentEquals(packet) == true) { waiting[slot] = false; return InputStatus.QUEUED }
        val status = send(packet)
        // Not open or rejected: nothing to retry; reopening resends every pad (force).
        waiting[slot] = status == InputStatus.QUEUE_FULL
        if (status == InputStatus.QUEUED) sent[slot] = packet
        return status
    }
    /** A release-all was queued: every known pad is neutral on the host now. */
    fun releasedAll() { for (slot in sent.indices) if (sent[slot] != null) sent[slot] = InputPackets.neutralPad(slot); waiting.fill(false) }
    fun forget(slot: Int) { sent[slot] = null; waiting[slot] = false }
    fun clear() { sent.fill(null); waiting.fill(false) }
}

/** Pad button bits, least significant first, as the host's virtual controller expects them. */
object PadButtons {
    const val A = 1 shl 0
    const val B = 1 shl 1
    const val X = 1 shl 2
    const val Y = 1 shl 3
    const val LB = 1 shl 4
    const val RB = 1 shl 5
    const val BACK = 1 shl 6
    const val START = 1 shl 7
    const val GUIDE = 1 shl 8
    const val LEFT_STICK = 1 shl 9
    const val RIGHT_STICK = 1 shl 10
    const val DPAD_UP = 1 shl 11
    const val DPAD_DOWN = 1 shl 12
    const val DPAD_LEFT = 1 shl 13
    const val DPAD_RIGHT = 1 shl 14
    const val ALL = (1 shl 15)-1
}

/** Normalised Android axis values to wire values. */
object PadMath {
    /** Lower bound for stick dead zones: enough to stop resting-stick noise flooding packets,
     * small because games apply their own dead zone on top of ours. */
    const val MIN_DEAD_ZONE = 0.05f
    const val MAX_DEAD_ZONE = 0.25f
    const val TRIGGER_DEAD_ZONE = 0.03f

    /** Dead zone from the device's reported flat region, bounded either side. */
    fun deadZone(flat: Float): Float = if (flat.isFinite()) flat.coerceIn(MIN_DEAD_ZONE,MAX_DEAD_ZONE) else MIN_DEAD_ZONE
    fun axis(value: Float): Int = if (!value.isFinite()) 0 else (value.coerceIn(-1f,1f)*32767f).roundToInt().coerceIn(-32768,32767)
    /**
     * Radial dead zone for one stick (x right, y down, each -1..1). Inside the zone reads centred;
     * outside is rescaled so full travel still reaches the edge and small deflections start at zero
     * instead of jumping to the dead-zone radius.
     */
    fun stick(x: Float, y: Float, deadZone: Float): Pair<Int,Int> {
        if (!x.isFinite() || !y.isFinite()) return 0 to 0
        val zone = deadZone.coerceIn(0f,0.9f)
        val magnitude = hypot(x,y)
        if (magnitude <= zone) return 0 to 0
        val factor = (magnitude-zone)/(1f-zone)/magnitude
        return axis(x*factor) to axis(y*factor)
    }
    /** Trigger value within its reported range (0..1 or a -1..1 axis resting at -1) to 0..255. */
    fun trigger(value: Float, min: Float = 0f, max: Float = 1f): Int {
        if (!value.isFinite() || !(max > min)) return 0
        val t = ((value-min)/(max-min)).coerceIn(0f,1f)
        if (t <= TRIGGER_DEAD_ZONE) return 0
        return (((t-TRIGGER_DEAD_ZONE)/(1f-TRIGGER_DEAD_ZONE))*255f).roundToInt().coerceIn(0,255)
    }
    /** HAT axes (-1 left/up, +1 right/down) to d-pad bits; half travel counts as pressed. */
    fun hat(x: Float, y: Float): Int {
        var bits = 0
        if (x <= -0.5f) bits = bits or PadButtons.DPAD_LEFT
        if (x >= 0.5f) bits = bits or PadButtons.DPAD_RIGHT
        if (y <= -0.5f) bits = bits or PadButtons.DPAD_UP
        if (y >= 0.5f) bits = bits or PadButtons.DPAD_DOWN
        return bits
    }
}

/**
 * Latest state of one controller. Key-event buttons, HAT d-pad bits and analog/digital triggers
 * are held separately so that releasing one source never clears another still held.
 */
class PadState {
    var keys = 0
    var hatX = 0f
    var hatY = 0f
    var lx = 0; var ly = 0; var rx = 0; var ry = 0
    var leftTrigger = 0; var rightTrigger = 0
    var leftTriggerKey = false; var rightTriggerKey = false
    fun setKey(bit: Int, down: Boolean) { keys = if (down) keys or bit else keys and bit.inv() }
    fun buttons() = (keys or PadMath.hat(hatX,hatY)) and PadButtons.ALL
    fun lt() = maxOf(leftTrigger,if (leftTriggerKey) 255 else 0)
    fun rt() = maxOf(rightTrigger,if (rightTriggerKey) 255 else 0)
    fun packet(pad: Int) = InputPackets.padState(pad,buttons(),lx,ly,rx,ry,lt(),rt())
    fun clear() { keys = 0; hatX = 0f; hatY = 0f; lx = 0; ly = 0; rx = 0; ry = 0; leftTrigger = 0; rightTrigger = 0; leftTriggerKey = false; rightTriggerKey = false }
}

/** Android device ids to stable pad indices 0..3, lowest free index first. */
class PadSlots(private val capacity: Int = InputPackets.PADS) {
    private val devices = arrayOfNulls<Int>(capacity)
    fun slot(deviceId: Int): Int? = devices.indexOf(deviceId).takeIf { it >= 0 }
    fun claim(deviceId: Int): Int? {
        slot(deviceId)?.let { return it }
        val free = devices.indexOfFirst { it == null }.takeIf { it >= 0 } ?: return null
        devices[free] = deviceId; return free
    }
    fun release(deviceId: Int): Int? = slot(deviceId)?.also { devices[it] = null }
    fun active(): List<Int> = devices.indices.filter { devices[it] != null }
    fun clear() = devices.fill(null)
}

/**
 * Relative pointer motion arrives as fractional pixels. Whole counts are sent, the remainder is
 * carried so slow movement is not lost, and anything beyond an i16 is split across packets.
 */
class RelativeAccumulator {
    private var restX = 0.0
    private var restY = 0.0
    fun add(dx: Double, dy: Double): List<ByteArray> {
        if (!dx.isFinite() || !dy.isFinite()) return emptyList()
        restX += dx; restY += dy
        // A burst over eight packets per axis is a glitch, not a hand movement.
        val limit = 32767L*8
        var x = restX.toLong(); var y = restY.toLong()
        restX -= x; restY -= y
        x = x.coerceIn(-limit,limit); y = y.coerceIn(-limit,limit)
        val packets = ArrayList<ByteArray>(1)
        while (x != 0L || y != 0L) {
            val sx = x.coerceIn(-32768L,32767L); val sy = y.coerceIn(-32768L,32767L)
            packets += InputPackets.relativeMouse(sx.toInt(),sy.toInt()); x -= sx; y -= sy
        }
        return packets
    }
    fun reset() { restX = 0.0; restY = 0.0 }
}
