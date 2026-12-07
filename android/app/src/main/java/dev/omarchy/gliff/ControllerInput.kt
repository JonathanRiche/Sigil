package dev.omarchy.gliff

import android.content.Context
import android.hardware.input.InputManager
import android.os.Handler
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent

/**
 * The session's host input-helper channel (controllers and relative mouse). A build whose native
 * library lacks the symbols, a refused open and a host that reports the helper unavailable all
 * read as "passthrough unavailable": nothing crashes, the regular Gliff controls keep working and
 * the user is told once per session. Main thread only.
 *
 * Native contract: packets are accepted as soon as openInput has been called. sendInput returns an
 * [InputStatus]: only NOT_OPEN (the host helper exited or the session is closing) closes the
 * channel here, and it is reopened only on an explicit trigger (a controller connecting or the
 * user turning game mouse on), never in a retry loop. QUEUE_FULL leaves it open; callers keep the
 * latest state and resend it. Pure apart from the default native calls, so it is unit-tested.
 */
class InputPassthrough(private val handle: () -> Long, private val unavailable: (String) -> Unit,
    private val nativeOpen: (Long) -> Boolean = { NativeCore.openInput(it) },
    private val nativeSend: (Long, ByteArray) -> Int = { session, packet -> NativeCore.sendInput(session,packet) }) {
    private var session = 0L
    private var opened = false
    /** Closed after a refused open, a failed send or a host "unavailable"; cleared by [open] with reopen. */
    private var closed = false
    /** The native library has no input symbols; nothing will ever change that in this process. */
    private var missing = false
    private var told = false
    /** Open for the current session handle. */
    val usable get() = opened && !closed && !missing && session != 0L && handle() == session
    fun reset() { session = 0L; opened = false; closed = false; told = false }
    /** Idempotent per session. [reopen] retries a closed channel; only explicit user/device triggers pass it. */
    fun open(reopen: Boolean = false): Boolean {
        val current = handle()
        if (current == 0L || missing) return false
        if (current != session) { reset(); session = current }
        if (closed && reopen) { closed = false; opened = false }
        if (opened || closed) return usable
        val accepted = try { nativeOpen(current) } catch (_: LinkageError) { missing(); return false }
        if (accepted) opened = true else refuse("Controller and game mouse passthrough could not start on this host")
        return usable
    }
    /** An [InputStatus] code. */
    fun send(packet: ByteArray): Int {
        if (!open()) return InputStatus.NOT_OPEN
        val status = try { nativeSend(session,packet) } catch (_: LinkageError) { missing(); return InputStatus.NOT_OPEN }
        return when (status) {
            InputStatus.QUEUED, InputStatus.QUEUE_FULL, InputStatus.REJECTED -> status
            // The helper has gone; the host also reports why with event 15, which is what the user sees.
            else -> { closed = true; InputStatus.NOT_OPEN }
        }
    }
    /** Event 15 from the host: state 1 ready, 0 unavailable with the host's reason. */
    fun hostStatus(ready: Boolean, text: String) {
        val current = handle()
        if (current == 0L) return
        if (current != session) { reset(); session = current }
        if (ready) return
        refuse("Controller and game mouse passthrough unavailable: " + text.trim().ifEmpty { "no reason given" })
    }
    private fun missing() { missing = true; refuse("Controllers and game mouse need a newer Sigil build; regular mouse input still works") }
    private fun refuse(text: String) {
        closed = true
        if (!told) { told = true; unavailable(text.take(240)) }
    }
}

/**
 * Game controllers attached to the phone, mapped to host pads 0..3. The latest state per pad is
 * sent whenever it changes, and resent every [HEARTBEAT_MS] while forwarding so the host helper's
 * watchdog (about 1.5 s of silence) can tell a live hold from a dead link. While a session is live
 * and no local text field or dialog owns input, every controller event is consumed so that B never
 * becomes Back and the d-pad never moves local focus. Main thread only.
 */
class ControllerInput(
    context: Context, private val ui: Handler, private val passthrough: InputPassthrough,
    /** A session is live: controller events are consumed. */
    private val live: () -> Boolean,
    /** Input may be delivered to the host now (foreground, session ready). */
    private val forward: () -> Boolean,
    /** Local UI owns input (a focused text field, a dialog or no window focus): nothing is forwarded. */
    private val local: () -> Boolean,
    private val notice: (String) -> Unit
) : InputManager.InputDeviceListener {
    private class Layout(val rightX: Int, val rightY: Int, val leftTrigger: Int, val rightTrigger: Int,
        val triggerMin: Float, val triggerMax: Float, val deadZone: Float, val analogTriggers: Boolean)
    private val input = context.getSystemService(InputManager::class.java)
    private val slots = PadSlots()
    private val pads = Array(InputPackets.PADS) { PadState() }
    private val outbox = PadOutbox { packet -> passthrough.send(packet) }
    private val layouts = HashMap<Int,Layout>()
    private var listening = false
    /** As far as we know every host pad is neutral, so a release would be redundant. */
    private var released = true
    private var beating = false
    private var retrying = false
    private val heartbeat = Runnable {
        beating = false
        if (!sending() || !passthrough.usable || slots.active().isEmpty()) return@Runnable
        for (slot in slots.active()) send(slot,force = true)
        beat()
    }
    private val retry = Runnable {
        retrying = false
        if (!sending()) return@Runnable
        for (slot in slots.active()) if (outbox.waiting(slot)) send(slot)
    }

    fun start() { if (!listening) { input?.registerInputDeviceListener(this,ui); listening = true } }
    fun stop() { if (listening) { input?.unregisterInputDeviceListener(this); listening = false }; idle() }

    fun handles(event: KeyEvent): Boolean {
        val code = event.keyCode
        if (KeyEvent.isGamepadButton(code)) return true
        if (!event.isFromSource(InputDevice.SOURCE_GAMEPAD) && !event.isFromSource(InputDevice.SOURCE_JOYSTICK)) return false
        // Full keyboards also report D-pad sources for their arrow keys; those stay keyboard keys.
        if (event.device?.keyboardType == InputDevice.KEYBOARD_TYPE_ALPHABETIC) return false
        return code in PAD_ONLY_KEYS
    }
    fun handles(event: MotionEvent) = event.isFromSource(InputDevice.SOURCE_JOYSTICK)

    /** Consumes the event when it belongs to a controller and a session is live. */
    fun key(event: KeyEvent): Boolean {
        if (!live()) return false
        // Local UI owns input: let it have the event, and let nothing stay held on the host.
        if (local()) { releaseAll(); return false }
        if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount > 0) return true
        val down = when (event.action) { KeyEvent.ACTION_DOWN -> true; KeyEvent.ACTION_UP -> false; else -> return true }
        val slot = claim(event.deviceId) ?: return true
        val pad = pads[slot]
        when (event.keyCode) {
            KeyEvent.KEYCODE_BUTTON_L2 -> if (!layout(event.deviceId,event.device).analogTriggers) pad.leftTriggerKey = down
            KeyEvent.KEYCODE_BUTTON_R2 -> if (!layout(event.deviceId,event.device).analogTriggers) pad.rightTriggerKey = down
            else -> BUTTONS[event.keyCode]?.let { pad.setKey(it,down) }
        }
        publish(slot); return true
    }
    fun motion(event: MotionEvent): Boolean {
        if (!live()) return false
        if (local()) { releaseAll(); return false }
        if (event.actionMasked != MotionEvent.ACTION_MOVE) return true
        val slot = claim(event.deviceId) ?: return true
        val layout = layout(event.deviceId,event.device); val pad = pads[slot]
        PadMath.stick(event.getAxisValue(MotionEvent.AXIS_X),event.getAxisValue(MotionEvent.AXIS_Y),layout.deadZone).let { pad.lx = it.first; pad.ly = it.second }
        PadMath.stick(event.getAxisValue(layout.rightX),event.getAxisValue(layout.rightY),layout.deadZone).let { pad.rx = it.first; pad.ry = it.second }
        if (layout.leftTrigger >= 0) pad.leftTrigger = PadMath.trigger(event.getAxisValue(layout.leftTrigger),layout.triggerMin,layout.triggerMax)
        if (layout.rightTrigger >= 0) pad.rightTrigger = PadMath.trigger(event.getAxisValue(layout.rightTrigger),layout.triggerMin,layout.triggerMax)
        pad.hatX = event.getAxisValue(MotionEvent.AXIS_HAT_X); pad.hatY = event.getAxisValue(MotionEvent.AXIS_HAT_Y)
        publish(slot); return true
    }

    /** Session became ready: announce controllers that are already attached so the host pad exists before the first press. */
    fun sessionReady() {
        val present = InputDevice.getDeviceIds().filter { controller(InputDevice.getDevice(it)) }
        if (present.isEmpty()) return
        present.forEach { claim(it) }
        passthrough.open(); flush()
        notice(if (present.size == 1) "Controller ready" else "${minOf(present.size,InputPackets.PADS)} controllers ready")
    }
    /**
     * Focus, app or local input gained: the host must not keep a held trigger. Physical releases
     * will not reach us. One release-all packet, which the core never refuses for queue space.
     */
    fun releaseAll() {
        idle()
        for (slot in slots.active()) pads[slot].clear()
        if (released || !forward() || !passthrough.usable) return
        if (passthrough.send(InputPackets.releaseAll()) == InputStatus.QUEUED) { outbox.releasedAll(); released = true }
    }
    /** Send every known pad's full state again, after the channel was reopened. */
    fun resend() = flush()
    /** The host tears its pads down with the session. */
    fun sessionEnded() {
        idle(); slots.clear(); pads.forEach { it.clear() }; outbox.clear(); layouts.clear(); released = true
    }

    override fun onInputDeviceAdded(deviceId: Int) {
        if (!live() || !controller(InputDevice.getDevice(deviceId))) return
        val slot = claim(deviceId) ?: run { notice("Controller connected; only ${InputPackets.PADS} are supported"); return }
        // A connecting controller is one of the explicit points where a stopped helper is reopened.
        passthrough.open(reopen = true); flush(); notice("Controller ${slot+1} connected")
    }
    override fun onInputDeviceRemoved(deviceId: Int) {
        layouts.remove(deviceId)
        val slot = slots.release(deviceId) ?: return
        pads[slot].clear(); outbox.forget(slot)
        // A disconnect is never refused for queue space.
        if (live()) { passthrough.send(InputPackets.padDisconnect(slot)); notice("Controller ${slot+1} disconnected") }
    }
    override fun onInputDeviceChanged(deviceId: Int) { layouts.remove(deviceId) }

    private fun claim(deviceId: Int): Int? = slots.claim(deviceId)
    private fun sending() = forward() && !local()
    private fun publish(slot: Int) { if (sending()) send(slot) }
    /**
     * Not open: the helper is gone until the next reopen, which resends every pad's full state
     * (see onInputDeviceAdded). Queue full: the pad's then-current state is retried shortly.
     */
    private fun send(slot: Int, force: Boolean = false) {
        val status = outbox.publish(slot,pads[slot].packet(slot),force)
        if (status == InputStatus.QUEUED) { released = false; beat() }
        if (outbox.retryNeeded && !retrying) { retrying = true; ui.postDelayed(retry,RETRY_MS) }
    }
    /** The host may have lost every pad (reopened helper): forget what it had, send all if allowed. */
    private fun flush() { outbox.clear(); if (sending()) for (slot in slots.active()) send(slot) }
    private fun beat() { if (!beating) { beating = true; ui.postDelayed(heartbeat,HEARTBEAT_MS) } }
    private fun idle() { ui.removeCallbacks(heartbeat); ui.removeCallbacks(retry); beating = false; retrying = false }
    private fun layout(deviceId: Int, device: InputDevice?): Layout = layouts.getOrPut(deviceId) {
        fun range(axis: Int) = device?.getMotionRange(axis,InputDevice.SOURCE_JOYSTICK)
        fun has(vararg axes: Int) = axes.all { range(it) != null }
        // Known pads (Android's vendor layouts) put the right stick on Z/RZ with LTRIGGER/RTRIGGER
        // (or BRAKE/GAS). Generic.kl maps unknown pads' right stick to RX/RY and triggers to Z/RZ.
        val triggers = when {
            has(MotionEvent.AXIS_LTRIGGER,MotionEvent.AXIS_RTRIGGER) -> MotionEvent.AXIS_LTRIGGER to MotionEvent.AXIS_RTRIGGER
            has(MotionEvent.AXIS_BRAKE,MotionEvent.AXIS_GAS) -> MotionEvent.AXIS_BRAKE to MotionEvent.AXIS_GAS
            has(MotionEvent.AXIS_RX,MotionEvent.AXIS_RY) && has(MotionEvent.AXIS_Z,MotionEvent.AXIS_RZ) -> MotionEvent.AXIS_Z to MotionEvent.AXIS_RZ
            else -> null
        }
        val rxRy = triggers?.first == MotionEvent.AXIS_Z || (triggers == null && has(MotionEvent.AXIS_RX,MotionEvent.AXIS_RY) && !has(MotionEvent.AXIS_Z,MotionEvent.AXIS_RZ))
        val triggerRange = triggers?.let { range(it.first) }
        val stick = range(MotionEvent.AXIS_X)
        Layout(
            if (rxRy) MotionEvent.AXIS_RX else MotionEvent.AXIS_Z, if (rxRy) MotionEvent.AXIS_RY else MotionEvent.AXIS_RZ,
            // Without a device (injected events) still read the standard trigger axes.
            triggers?.first ?: if (device == null) MotionEvent.AXIS_LTRIGGER else -1,
            triggers?.second ?: if (device == null) MotionEvent.AXIS_RTRIGGER else -1,
            triggerRange?.min ?: 0f, triggerRange?.max ?: 1f,
            PadMath.deadZone(stick?.flat ?: 0f), triggers != null)
    }
    companion object {
        /** Held state is resent this often; the host helper releases pads after ~1500 ms of silence. */
        const val HEARTBEAT_MS = 500L
        const val RETRY_MS = 50L
        /** A physical device Android classified as a gamepad or joystick (it assigns those a player number). */
        fun controller(device: InputDevice?): Boolean {
            if (device == null || device.isVirtual || device.controllerNumber <= 0) return false
            val sources = device.sources
            return sources and InputDevice.SOURCE_GAMEPAD == InputDevice.SOURCE_GAMEPAD || sources and InputDevice.SOURCE_JOYSTICK == InputDevice.SOURCE_JOYSTICK
        }
        /** Keys that are controller input only when they come from a controller rather than a keyboard. */
        private val PAD_ONLY_KEYS = setOf(KeyEvent.KEYCODE_DPAD_UP,KeyEvent.KEYCODE_DPAD_DOWN,KeyEvent.KEYCODE_DPAD_LEFT,KeyEvent.KEYCODE_DPAD_RIGHT,
            KeyEvent.KEYCODE_DPAD_CENTER,KeyEvent.KEYCODE_BACK,KeyEvent.KEYCODE_MENU)
        /** Android controller keycodes to host pad bits. Some pads send Back/Menu for View/Menu. */
        val BUTTONS = mapOf(
            KeyEvent.KEYCODE_BUTTON_A to PadButtons.A, KeyEvent.KEYCODE_BUTTON_B to PadButtons.B,
            KeyEvent.KEYCODE_BUTTON_X to PadButtons.X, KeyEvent.KEYCODE_BUTTON_Y to PadButtons.Y,
            KeyEvent.KEYCODE_BUTTON_L1 to PadButtons.LB, KeyEvent.KEYCODE_BUTTON_R1 to PadButtons.RB,
            KeyEvent.KEYCODE_BUTTON_SELECT to PadButtons.BACK, KeyEvent.KEYCODE_BACK to PadButtons.BACK,
            KeyEvent.KEYCODE_BUTTON_START to PadButtons.START, KeyEvent.KEYCODE_MENU to PadButtons.START,
            KeyEvent.KEYCODE_BUTTON_MODE to PadButtons.GUIDE,
            KeyEvent.KEYCODE_BUTTON_THUMBL to PadButtons.LEFT_STICK, KeyEvent.KEYCODE_BUTTON_THUMBR to PadButtons.RIGHT_STICK,
            KeyEvent.KEYCODE_DPAD_UP to PadButtons.DPAD_UP, KeyEvent.KEYCODE_DPAD_DOWN to PadButtons.DPAD_DOWN,
            KeyEvent.KEYCODE_DPAD_LEFT to PadButtons.DPAD_LEFT, KeyEvent.KEYCODE_DPAD_RIGHT to PadButtons.DPAD_RIGHT)
    }
}
