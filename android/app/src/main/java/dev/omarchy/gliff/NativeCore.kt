package dev.omarchy.gliff

/** Explicit session bridge. See INTERFACE.md. */
object NativeCore {
    val available: Boolean = try {
        System.loadLibrary("gliff_android_core")
        true
    } catch (_: UnsatisfiedLinkError) {
        false
    }

    external fun openSession(host: String, port: Int, user: String, privateKey: String, passphrase: String, fingerprint: String, maxWidth: Int, maxHeight: Int): Long
    external fun openSessionWithMode(host: String, port: Int, user: String, privateKey: String, passphrase: String, fingerprint: String, maxWidth: Int, maxHeight: Int, headless: Boolean): Long
    external fun remoteAction(handle: Long, kind: Int, identity: String): Boolean
    external fun openSessionOnOutput(host: String, port: Int, user: String, privateKey: String, passphrase: String, fingerprint: String, maxWidth: Int, maxHeight: Int, output: String): Long
    external fun pollEvent(handle: Long): ByteArray?
    external fun sendControl(handle: Long, kind: Int, a: Double, b: Double, c: Int, d: Int): Boolean
    external fun setClipboard(handle: Long, text: String): Boolean
    external fun requestClipboard(handle: Long): Boolean
    external fun closeSession(handle: Long)
    external fun viewport(width: Int, height: Int): Long
    /** Host input-helper channel (controllers, relative mouse); idempotent per session. Older native
     * builds lack these symbols, so callers catch LinkageError (see InputPassthrough). */
    external fun openInput(handle: Long): Boolean
    /** Queue one packet built by InputPackets. Returns an [InputStatus] code: 0 queued, 1 queue full
     * (resend the latest state shortly), 2 not open, 3 rejected. */
    external fun sendInput(handle: Long, packet: ByteArray): Int
    /** Desktop audio (the host's default-sink monitor; desktop speakers keep playing) on or off for this
     * session. Idempotent. 0 for an unknown, closing or finished session; otherwise, for on, the run number
     * (1 or more) that this start's event 16 statuses carry (a new one each time audio goes from off to on),
     * and for off, 1. Older native builds lack these symbols, so callers catch LinkageError. */
    external fun setAudio(handle: Long, on: Boolean): Int
    /** Non-blocking: one queued packet `[sequence u32 LE][flags u8][Opus packet]` (see AudioPacket), or null.
     * Poll from one thread only. */
    external fun pollAudio(handle: Long): ByteArray?
}
